defmodule Lemieux.Providers.ReqLLM.Pricing do
  @moduledoc false

  # Direct requests use one set of catalog and cache rules on the way in
  # (reservation) and on the way out (reported spend). Routes own both.
  alias Lemieux.Entry
  alias Lemieux.ModelSpec
  alias Lemieux.Providers.ReqLLM.PriceBands
  alias Lemieux.Providers.ReqLLM.PromptCache
  alias Lemieux.Request
  alias Lemieux.Usage

  # Direct calls stream a response rather than submit a batch. Leaving this
  # known field absent makes a catalog's batch discount unresolved, turning
  # both budget estimates and reported costs into unknown pricing. Preserve
  # explicit host context, including an intentionally incomplete one.
  @doc "Extracts the pricing context for a request."
  @spec pricing_context(options :: keyword()) :: map() | keyword() | nil
  def pricing_context(options),
    do: Keyword.get(options, :pricing_context, %{api: "realtime"})

  # A realistic upper estimate, not a worst case. The old one priced every
  # encoded byte as a token and reserved the model's whole output limit — 64K
  # tokens for a Sonnet-class model, about a dollar a request — so
  # `--max-cost-usd 5` stopped a session after two or three turns that had
  # cost cents. Unknown pricing still answers `nil`, and the gate still refuses.
  @doc "Estimates the cost of a request using the selected model and options."
  @spec estimate(
          request :: Request.t(),
          model :: LLMDB.Model.t(),
          options :: keyword(),
          policy :: map()
        ) ::
          number() | nil
  def estimate(request, model, options, policy) do
    output = output_reservation(request, model)

    if is_integer(output) and output >= 0 do
      {input, observed} = input_estimate(request, policy)

      {cached, written} = cache_estimate(request, policy, model, input, observed)

      usage = %{
        input_tokens: input,
        output_tokens: output,
        cached_tokens: cached,
        cache_creation_tokens: written,
        input_includes_cached: true
      }

      usage = write_lifetime(usage, written, policy)

      case ReqLLM.Billing.calculate(usage, model, estimate_pricing_context(options)) do
        {:ok, %{total: total}} ->
          total

        {:ok, nil} when written > 0 and policy.ttl != nil ->
          nil

        {:ok, nil} ->
          fallback_estimate(options, model, input, cached, written, output)
      end
    end
  end

  defp write_lifetime(usage, written, policy) do
    ttl = policy.ttl || if(policy.kind in [:claude, :azure_claude, :router_claude], do: "5m")

    if written > 0 and ttl != nil,
      do: Map.put(usage, :cache_write_tokens_by_ttl, %{ttl => written}),
      else: usage
  end

  defp cache_estimate(request, policy, model, input, observed) do
    cold = request.context[:cost_reservation] == true or policy.mode == :off or policy.single
    cached = if cold, do: 0, else: observed
    # Even the shortest supported premium cache requires 1,024 tokens.
    writing = input >= 1_024 and PromptCache.writes?(policy) and premium?(model)
    {cached, if(writing, do: input - cached, else: 0)}
  end

  defp premium?(%{cost: %{input: input, cache_write: write}}) when is_number(write),
    do: write > input

  defp premium?(_), do: false

  defp fallback_estimate(options, model, input, cached, written, output) do
    if Keyword.has_key?(options, :service_tier),
      do: nil,
      else: list_rate_estimate(comparison_catalog(model), input, cached, written, output)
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

  defp list_rate_estimate(model, input, cached, written, output) do
    case list_rates(model, input) do
      nil ->
        nil

      rates ->
        list_rate_cost(rates, %{
          input: input - cached - written,
          cached: cached,
          written: written,
          output: output,
          reasoning: 0,
          reasoning_billed?: false
        })
    end
  end

  # Billing may leave the rate unresolved. Match the same full-request
  # bands as compaction, counting cache reads and writes once. Otherwise
  # use flat USD list rates for ordinary requests and label the fallback in reported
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
  defp list_rates(model, input) do
    case PriceBands.from_model(model) do
      [%{up_to: limit} = low, high] ->
        band = if input > limit, do: high, else: low

        %{
          input: band.input_per_million,
          output: band.output_per_million,
          cache_read: band.cached_input_per_million,
          cache_write: Map.get(band, :cache_write_per_million, band.input_per_million),
          reasoning: nil
        }

      [] ->
        flat_rates(model)
    end
  end

  defp flat_rates(%{cost: %{input: input, output: output} = cost, pricing: pricing})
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

  defp flat_rates(_model), do: nil

  defp rate_or(rate, _fallback) when is_number(rate), do: rate
  defp rate_or(_rate, fallback), do: fallback

  defp total_input(tokens), do: tokens.input + tokens.cached + tokens.written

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

  @doc "Accounts for reported usage including the applicable cost basis."
  @spec account_usage(usage :: map(), model :: String.t()) :: map()
  def account_usage(usage, model) do
    usage = price_at_list_rates(usage, model)

    usage =
      Map.put_new(usage, "cache_reporting", %{
        "read" => Usage.cache_reported?(usage, "read"),
        "write" => Usage.cache_reported?(usage, "write")
      })

    if ModelSpec.provider(model) in ~w(openai_codex ollama_cloud zai_coder zai_coding_plan) do
      # A zero in a credits/subscription catalog is not a free USD tariff.
      comparison =
        with true <- whole_usage?(usage),
             {:ok, catalog} <- ReqLLM.model(comparison_reference(model)),
             tokens = measured_tokens(usage),
             rates when is_map(rates) <- list_rates(catalog, total_input(tokens)) do
          list_rate_cost(rates, tokens)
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

  # Only compare identical USD tariffs. Repricing both sides avoids treating
  # a list-price fallback, subscription or missing meter as money saved.
  @doc "Adds the estimated savings attributable to cached tokens."
  @spec cache_savings(usage :: map(), model :: LLMDB.Model.t(), options :: keyword()) :: map()
  def cache_savings(usage, model, options) do
    with %{"status" => "priced"} <- usage["pricing"],
         nil <- usage["cost_basis"],
         nil <- options[:service_tier],
         true <- whole_usage?(usage),
         %{"read" => true, "write" => true} <- usage["cache_reporting"],
         %{input: input, cached: reads, written: writes} <- measured_tokens(usage),
         full = input + reads + writes,
         true <- full > 0,
         context = pricing_context(options),
         {:ok, %{currency: "USD", total: total}} <-
           ReqLLM.Billing.calculate(usage, model, context),
         true <- matches_charge?(usage, total),
         cold =
           Map.merge(usage, %{
             "input_tokens" => full,
             "cache_read_tokens" => 0,
             "cache_write_tokens" => 0,
             "cache_write_tokens_by_ttl" => nil
           }),
         {:ok, %{currency: "USD", total: baseline}} <-
           ReqLLM.Billing.calculate(cold, model, context) do
      Map.put(usage, "cache_savings_usd", Float.round((baseline - total) * 1.0, 9))
    else
      _ -> usage
    end
  end

  defp matches_charge?(usage, total) do
    cost = Usage.cost_usd(usage)
    is_number(cost) and abs(cost - total) < 1.0e-8
  end

  defp comparison_reference("openai_codex:" <> id), do: "openai:" <> id
  defp comparison_reference(model), do: model

  @doc "Computes a list-price comparison from the model's published rates."
  @spec price_at_list_rates(usage :: map(), model :: String.t()) :: map()
  def price_at_list_rates(usage, model) when is_map(usage) and is_binary(model) do
    with false <- is_number(Usage.cost_usd(usage)),
         true <- whole_usage?(usage),
         true <- short_writes?(usage["cache_write_tokens_by_ttl"]),
         {:ok, catalog} <- ReqLLM.model(model),
         tokens = measured_tokens(usage),
         rates when is_map(rates) <-
           list_rates(catalog, total_input(tokens)) do
      cost = list_rate_cost(rates, tokens)

      usage
      |> Map.put("cost_usd", cost)
      |> Map.put("pricing", %{"status" => "list_rates", "currency" => "USD", "total" => cost})
    else
      _unpriced -> usage
    end
  end

  defp short_writes?(nil), do: true

  defp short_writes?(groups) when is_map(groups),
    do: Enum.all?(groups, fn {ttl, n} -> ttl == "5m" or n == 0 end)

  defp short_writes?(_), do: false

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

  # New output and appended content cannot have been cache reads on the
  # previous call. Keep the measured count as an upper bound, and only
  # reuse it while the original request still matches the same prefix.
  defp input_estimate(request, policy) do
    with {measured, entry, before, suffix} <- last_measured(Enum.reverse(request.entries), []),
         true <- same_prefix?(request, policy, entry, before) do
      added_only = %{request | entries: suffix, system: nil, tools: []}
      added = div(Request.input_bytes(added_only), @bytes_per_token)
      input = max(measured.total + measured.output + added, 1)

      cached =
        if DateTime.diff(DateTime.utc_now(), entry.at) in 0..299, do: measured.cached, else: 0

      {input, min(cached, measured.total)}
    else
      _ -> {max(div(Request.input_bytes(request), @bytes_per_token), 1), 0}
    end
  end

  defp same_prefix?(request, policy, %{usage: usage}, before) do
    case usage do
      %{"model" => prior} when prior != request.model ->
        false

      %{"prompt_cache" => %{"prefix_sha256" => digest, "single_use" => false}} ->
        PromptCache.digest(policy, %{request | entries: Enum.reverse(before)}) == digest

      %{"model" => _} ->
        false

      # Bare usage supplied by an embedder predates request receipts.
      _ ->
        true
    end
  end

  # Reverse once. The suffix after the last measurement is usually just
  # one tool result or prompt. Avoid indexing every entry and walking from
  # the beginning again to extract that suffix.
  defp last_measured([], _suffix), do: nil

  defp last_measured([%Entry{type: :assistant, usage: usage} = entry | rest], suffix)
       when is_map(usage) do
    measured = measured_input(usage)

    if measured.total > 0 and whole_usage?(usage),
      do: {measured, entry, rest, suffix},
      else: last_measured(rest, [entry | suffix])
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
