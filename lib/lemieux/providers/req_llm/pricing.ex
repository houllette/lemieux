defmodule Lemieux.Providers.ReqLLM.Pricing do
  @moduledoc false

  # Direct requests use one set of catalog and cache rules on the way in
  # (reservation) and on the way out (reported spend). Routes own both.
  alias Lemieux.Entry
  alias Lemieux.ModelSpec
  alias Lemieux.Request
  alias Lemieux.Usage

  # Direct calls stream a response rather than submit a batch. Leaving this
  # known field absent makes a catalog's batch discount unresolved, turning
  # both budget estimates and reported costs into unknown pricing. Preserve
  # explicit host context, including an intentionally incomplete one.
  @spec pricing_context(options :: keyword()) :: map() | keyword() | nil
  def pricing_context(options),
    do: Keyword.get(options, :pricing_context, %{api: "realtime"})

  # If LLMDB gains complete conditional tariffs, adapt them at this provider
  # boundary for direct, resolved requests. The same validated price curve
  # should inform both this budget estimate and Session's price preflight;
  # otherwise a long-context request could trigger compaction at one rate but
  # be admitted against a different one. Gateway routes keep their own tariff.
  #
  # A realistic upper estimate, not a worst case. The old one priced every
  # encoded byte as a token and reserved the model's whole output limit — 64K
  # tokens for a Sonnet-class model, about a dollar a request — so
  # `--max-cost-usd 5` stopped a session after two or three turns that had
  # cost cents. Unknown pricing still answers `nil`, and the gate still refuses.
  @spec estimate(request :: Request.t(), model :: LLMDB.Model.t(), options :: keyword()) ::
          number() | nil
  def estimate(request, model, options) do
    output = output_reservation(request, model)

    if is_integer(output) and output >= 0 do
      {input, cached} = input_estimate(request)

      usage = %{
        input_tokens: input,
        output_tokens: output,
        cached_tokens: cached,
        cache_creation_tokens: 0,
        input_includes_cached: true
      }

      case ReqLLM.Billing.calculate(usage, model, estimate_pricing_context(options)) do
        {:ok, %{total: total}} ->
          total

        {:ok, nil} ->
          fallback_estimate(options, model, input, cached, output)
      end
    end
  end

  defp fallback_estimate(options, model, input, cached, output) do
    if Keyword.has_key?(options, :service_tier),
      do: nil,
      else: list_rate_estimate(comparison_catalog(model), input, cached, output)
  end

  defp comparison_catalog(%{provider: :openai_codex, id: id} = model) do
    case ReqLLM.model("openai:" <> id) do
      {:ok, reference} -> reference
      _unknown -> model
    end
  end

  defp comparison_catalog(model), do: model

  # A budget reservation uses the requested tier, never claims that it was the
  # tier actually billed. Actual usage keeps ReqLLM's returned-tier accounting.
  defp estimate_pricing_context(options) do
    context = pricing_context(options)

    case Keyword.get(options, :service_tier) do
      nil ->
        context

      tier ->
        context
        |> Map.new()
        |> Map.drop([:service_tier, "service_tier"])
        |> Map.put(:service_tier, tier)
    end
  end

  # The estimate's shape of a usage: the cached share of the input read at the
  # cache-read rate, no writes, nothing reasoned yet.
  defp list_rate_estimate(model, input, cached, output) do
    case list_rates(model) do
      nil ->
        nil

      rates ->
        list_rate_cost(rates, %{
          input: input - cached,
          cached: cached,
          written: 0,
          output: output,
          reasoning: 0,
          reasoning_billed?: false
        })
    end
  end

  # An unresolved conditional tariff (region, batch, context length)
  # can leave an otherwise priced model without an estimate. Use its flat
  # USD list rates for ordinary requests and label the fallback in reported
  # usage. An explicit service tier needs its actual tariff. Charging the
  # standard rate for priority service would under-reserve a capped job.
  #
  # Rates that cannot be list prices answer `nil`, and the gate refuses as it
  # always did: none; negative (OpenRouter's routers carry -1,000,000 as a
  # "priced by whatever answers" sentinel, which would make a cap impossible
  # to reach); or not in USD (Z.AI's coding plan is priced in credits, and its
  # zero rates would read as free). Reasoning is priced as `ReqLLM.Billing`
  # would: at `cost.reasoning` when the model has one, else at the output rate
  # when the usage says reasoning is billed beside output (Gemini), else not
  # at all (OpenAI counts it inside `output_tokens`).
  defp list_rates(%{cost: %{input: input, output: output} = cost, pricing: pricing})
       when is_number(input) and input >= 0 and is_number(output) and output >= 0 do
    rates = %{
      input: input,
      output: output,
      cache_read: rate_or(Map.get(cost, :cache_read), input),
      cache_write: rate_or(Map.get(cost, :cache_write), input),
      reasoning: Map.get(cost, :reasoning)
    }

    usd? = Map.get(pricing || %{}, :currency) in [nil, "USD"]

    if usd? and Enum.all?(Map.values(rates), &(is_nil(&1) or (is_number(&1) and &1 >= 0))),
      do: rates
  end

  defp list_rates(_model), do: nil

  defp rate_or(rate, _fallback) when is_number(rate), do: rate
  defp rate_or(_rate, fallback), do: fallback

  defp list_rate_cost(rates, tokens) do
    reasoning =
      cond do
        is_number(rates.reasoning) -> tokens.reasoning * rates.reasoning
        tokens.reasoning_billed? -> tokens.reasoning * rates.output
        true -> 0
      end

    cost =
      max(tokens.input, 0) * rates.input + tokens.cached * rates.cache_read +
        tokens.written * rates.cache_write + tokens.output * rates.output + reasoning

    Float.round(cost / 1_000_000, 6)
  end

  @spec account_usage(usage :: map(), model :: String.t()) :: map()
  def account_usage(usage, model) do
    usage = price_at_list_rates(usage, model)

    usage =
      Map.put_new(usage, "cache_reporting", %{
        "read" => cache_reported?(usage, "cache_read_tokens", "cached_tokens"),
        "write" => cache_reported?(usage, "cache_write_tokens", "cache_creation_tokens")
      })

    if ModelSpec.provider(model) in ~w(openai_codex ollama_cloud zai_coder zai_coding_plan) do
      # A zero in a credits/subscription catalog is not a free USD tariff.
      comparison =
        with true <- whole_usage?(usage),
             {:ok, catalog} <- ReqLLM.model(comparison_reference(model)),
             rates when is_map(rates) <- list_rates(catalog) do
          list_rate_cost(rates, measured_tokens(usage))
        else
          _unknown -> nil
        end

      usage
      |> Map.drop(["cost", "total_cost"])
      |> Map.put("cost_basis", "api_equivalent")
      |> Map.put("cost_reference", comparison_reference(model))
      |> Map.put("cost_usd", comparison)
    else
      usage
    end
  end

  defp comparison_reference("openai_codex:" <> id), do: "openai:" <> id
  defp comparison_reference(model), do: model

  defp cache_reported?(usage, key, alias_key) do
    usage_count(usage, [key, alias_key]) > 0 or
      Enum.any?(["input_tokens_details", "prompt_tokens_details"], fn field ->
        details = Map.get(usage, field) || %{}
        Enum.any?([key, alias_key], &is_number(Map.get(details, &1)))
      end)
  end

  @spec price_at_list_rates(usage :: map(), model :: String.t()) :: map()
  def price_at_list_rates(usage, model) when is_map(usage) and is_binary(model) do
    with false <- is_number(Usage.cost_usd(usage)),
         true <- whole_usage?(usage),
         {:ok, catalog} <- ReqLLM.model(model),
         rates when is_map(rates) <- list_rates(catalog) do
      cost = list_rate_cost(rates, measured_tokens(usage))

      usage
      |> Map.put("cost_usd", cost)
      |> Map.put("pricing", %{"status" => "list_rates", "currency" => "USD", "total" => cost})
    else
      _unpriced -> usage
    end
  end

  defp whole_usage?(usage) do
    reported? =
      case Map.get(usage, "usage_reported") do
        nil ->
          true

        true ->
          true

        %{} = reported ->
          Map.get(reported, "input") != false and Map.get(reported, "output") != false

        _unreported ->
          false
      end

    reported? and is_number(usage["input_tokens"]) and is_number(usage["output_tokens"]) and
      Map.get(usage, "billing_usage_complete") != false
  end

  # The counts as the adapter normalized them: string keys, in the names `req_llm` and
  # the providers use. OpenAI counts cached and written tokens inside
  # `input_tokens` and says so with `input_includes_cached`; Anthropic reports
  # them beside it.
  defp measured_tokens(usage) do
    input = usage_count(usage, ["input_tokens"])
    cached = usage_count(usage, ["cache_read_tokens", "cached_tokens", "cache_read_input_tokens"])

    written =
      usage_count(usage, [
        "cache_write_tokens",
        "cache_creation_tokens",
        "cache_creation_input_tokens"
      ])

    uncached =
      if Map.get(usage, "input_includes_cached") in [true, "true"],
        do: max(input - cached - written, 0),
        else: input

    %{
      input: uncached,
      cached: cached,
      written: written,
      output: usage_count(usage, ["output_tokens"]),
      reasoning: usage_count(usage, ["reasoning_tokens"]),
      reasoning_billed?: Map.get(usage, "add_reasoning_to_cost") in [true, "true"]
    }
  end

  # About four bytes to a token for text, code and the JSON around them. Tool
  # descriptions and schemas are counted too: they are part of the request even
  # though they are not transcript entries.
  @bytes_per_token 4

  # What a turn is assumed to write when nothing better is known: enough for a
  # long answer or a substantial file, far below the 64K or 128K output limits
  # of current models, which almost no agent turn approaches.
  @output_reservation 8_192

  # The input the request will be billed for, and how much of it the provider
  # will likely read from cache. The last request that reported usage is the
  # best evidence there is: its measured input, plus the answer it produced
  # (now part of the conversation), plus whatever was added after it. With no
  # measurement yet, the whole request is estimated from its bytes and nothing
  # is assumed cached. The cache share is the one that request observed —
  # reads only, so a prefix that was being written rather than read is still
  # priced as ordinary input.
  defp input_estimate(%Request{} = request) do
    case last_measured(Enum.reverse(request.entries), []) do
      {measured, after_anchor} ->
        # The measurement already paid for the system prompt and the tools.
        added_only = %{request | entries: after_anchor, system: nil, tools: []}
        added = div(Request.input_bytes(added_only), @bytes_per_token)
        input = max(measured.total + measured.output + added, 1)
        cached = if measured.total > 0, do: div(input * measured.cached, measured.total), else: 0
        {input, min(cached, input)}

      nil ->
        {max(div(Request.input_bytes(request), @bytes_per_token), 1), 0}
    end
  end

  # Reverse once. The suffix after the last measurement is usually just
  # one tool result or prompt. Avoid indexing every entry and walking from
  # the beginning again to extract that suffix.
  defp last_measured([], _suffix), do: nil

  defp last_measured([%Entry{type: :assistant, usage: usage} = entry | rest], suffix)
       when is_map(usage) do
    measured = measured_input(usage)
    if measured.total > 0, do: {measured, suffix}, else: last_measured(rest, [entry | suffix])
  end

  defp last_measured([entry | rest], suffix), do: last_measured(rest, [entry | suffix])

  # Anthropic reports cache reads and writes beside `input_tokens`; OpenAI
  # counts cached tokens inside it. `input_includes_cached` says which, as it
  # does for `Lemieux.Context`.
  defp measured_input(usage) do
    input = usage_count(usage, ["input_tokens"])
    cached = usage_count(usage, ["cache_read_tokens", "cached_tokens"])
    written = usage_count(usage, ["cache_write_tokens", "cache_creation_tokens"])

    uncached =
      if Map.get(usage, "input_includes_cached") in [true, "true"],
        do: max(input - cached - written, 0),
        else: input

    %{
      total: uncached + cached + written,
      cached: cached,
      output: usage_count(usage, ["output_tokens"]) + usage_count(usage, ["reasoning_tokens"])
    }
  end

  defp usage_count(usage, keys) do
    Enum.find_value(keys, 0, fn key ->
      case Map.get(usage, key) do
        count when is_integer(count) and count >= 0 -> count
        _absent -> nil
      end
    end)
  end

  # An explicit `max_tokens` is the host's own cap and the true ceiling. Without
  # one, the reservation is realistic: twice the largest answer this
  # conversation has produced, at least `@output_reservation`, never above what
  # the model can emit.
  defp output_reservation(request, model) do
    case Keyword.get(request.params, :max_tokens) do
      max_tokens when is_integer(max_tokens) ->
        max_tokens

      _unset ->
        observed = 2 * largest_output(request.entries)
        reservation = max(@output_reservation, observed)

        case get_in(model.limits || %{}, [:output]) do
          limit when is_integer(limit) and limit > 0 -> min(reservation, limit)
          _unknown -> reservation
        end
    end
  end

  defp largest_output(entries) do
    Enum.reduce(entries, 0, fn
      %Entry{type: :assistant, usage: usage}, largest when is_map(usage) ->
        max(largest, measured_input(usage).output)

      _other, largest ->
        largest
    end)
  end
end
