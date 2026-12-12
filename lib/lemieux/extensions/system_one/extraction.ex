defmodule Lemieux.Extensions.SystemOne.Extraction do
  @moduledoc """
  Typed, source-grounded extraction for a host with a known schema.

  Call from a root request hook only after deciding which source the
  extractor may see. Choose one route and an explicit model.

  With `cloudflare: %{account_id: id, api_key: token}` and `model: "clairic"`
  or `"clairic-flash"`, ReqLLM sends that text and the field specifications
  to Workers AI. Pass explicit rates for cost-limited work. The extension
  never searches the environment or a decision provider for these keys.

  For an in-process or local extractor, supply a trusted, single-request
  function under `:extract`. The function takes the UTF-8 state and fields
  and returns a map in the Clairic text extraction format. It owns its
  transport, authentication and cancellation at the service. A decision
  endpoint does not establish this capability.

  `ask/4` checks budgets and records a digest, timing, outcome counts and
  usage in the session. It never stores extracted text in that document.
  The default is three attempts per session, 10 seconds each. Extraction
  is slower than scoring, so it has a separate deadline. A retry,
  interrupted attempt or duplicate input does not send another request.
  An unavailable or malformed response returns `:skip`. Keep the original
  evidence available for reasoning.

  `validate/4` is the pure check for an already obtained response. An
  accepted span is a literal with half-open Unicode code point offsets.
  It can still refer to the wrong job, file or point in time. A high null
  probability is a suggestion that a field is absent. It cannot prove
  absence. Require independent validation before using a field directly.
  Nothing in this module authorizes an action or supplies a tool argument.
  """
  alias Lemieux.Extensions.SystemOne.Client
  alias Lemieux.Extensions.SystemOne.Decision
  alias Lemieux.Extensions.SystemOne.Scorer
  alias Lemieux.{JobBudget, Session}
  alias ReqLLM.Providers.CloudflareWorkersAI.Clairic

  @namespace "systemone_inference.extraction"
  @opts ~w(model extract cloudflare max_evaluations timeout_ms input_per_million output_per_million max_cost_usd reservation_per_call_usd)a
  @type field :: {:span, String.t() | integer(), [non_neg_integer()]} | :absent | :uncertain
  @type result :: {:ok, %{String.t() => field()}} | :skip

  @doc """
  Evaluate up to eight named fields on at most 16,000 bytes of text.
  Define each as a string-keyed map with `type` (`text` or an integer
  `number`) and a short `instructions` string. The reply must identify
  the requested model, report token usage and contain exactly these keys.
  """
  @spec ask(context :: map(), state :: String.t(), fields :: map(), opts :: keyword()) :: result()
  def ask(ctx, state, fields, opts) do
    opts = Keyword.merge([max_evaluations: 3, timeout_ms: 10_000], opts)

    with true <- eligible?(ctx, opts) and valid_input?(state, fields),
         {:ok, doc} <- Session.document(ctx.session, @namespace),
         ledger = doc.value || %{"attempts" => 0, "keys" => []},
         key = Decision.digest({opts[:model], fields, state}),
         true <- allowed?(ctx, ledger, key, opts),
         {:ok, claim} <-
           Session.put_document(
             ctx.session,
             @namespace,
             doc.revision,
             Map.put(ledger, "pending", key),
             charge: {:reserve, opts[:reservation_per_call_usd]}
           ) do
      opts = Keyword.merge(opts, job_budget: ctx[:job_budget], requested_model: opts[:model])

      call = fn -> extract(opts, state, fields) end

      case Scorer.metered(@namespace, opts, call) do
        {:ok, reply, usage, ms} ->
          result = validate(state, fields, reply, opts[:model])
          observed(ctx, result, usage, ms)
          settle(ctx.session, claim, ledger, result, usage, ms)

        :skip ->
          Session.put_document(ctx.session, @namespace, claim.revision, ledger, charge: :release)
          :skip
      end
    else
      _ -> :skip
    end
  end

  defp observed(ctx, result, usage, ms) do
    status = if result == :skip, do: :failed, else: :ok

    Decision.observe(ctx, :extraction, status, %{
      calls: 1,
      latency_ms: ms,
      cost_usd: usage["cost_usd"]
    })
  end

  defp eligible?(ctx, opts) do
    is_nil(ctx[:retry]) and Decision.root_prompt?(ctx) and
      Keyword.drop(opts, @opts) == [] and route?(opts[:extract], opts[:cloudflare], opts[:model]) and
      is_binary(opts[:model]) and byte_size(opts[:model]) in 1..128 and
      opts[:max_evaluations] in 1..64 and opts[:timeout_ms] in 1..90_000 and
      Scorer.valid_costs?(opts)
  end

  defp extract(opts, state, fields) do
    reply = Client.bounded(opts[:timeout_ms], fn -> invoke(opts, state, fields) end)
    {reply, Scorer.extraction_usage(reply, opts)}
  end

  defp route?(fun, nil, _) when is_function(fun, 2), do: true

  defp route?(nil, %{account_id: id, api_key: key} = cloud, model)
       when model in ["clairic", "clairic-flash"] and is_binary(id) and is_binary(key) do
    Map.drop(cloud, [:account_id, :api_key, :adapter]) == %{} and
      id =~ ~r/\A[0-9a-fA-F]{32}\z/ and String.trim(key) != "" and
      (is_nil(cloud[:adapter]) or is_function(cloud[:adapter], 1))
  end

  defp route?(_, _, _), do: false

  defp invoke(opts, state, fields) do
    if cloud = opts[:cloudflare] do
      http = [redirect: false, retry: false]
      http = if cloud[:adapter], do: Keyword.put(http, :adapter, cloud.adapter), else: http

      result =
        Clairic.extract(opts[:model], state, fields,
          account_id: cloud.account_id,
          api_key: cloud.api_key,
          max_retries: 0,
          receive_timeout: opts[:timeout_ms],
          total_timeout: :infinity,
          req_http_options: http
        )

      case result do
        {:ok, %ReqLLM.Response{provider_meta: %{raw_response: %{"result" => reply}}}} ->
          reply

        {:error, %{status: status, response_body: %{"result" => reply}}}
        when status in 200..299 and is_map(reply) ->
          # A successful HTTP exchange with an invalid extraction can
          # still incur usage. Never pass rejected answers to validation.
          Map.take(reply, ["model", "usage"])

        _ ->
          :error
      end
    else
      opts[:extract].(state, fields)
    end
  end

  defp allowed?(ctx, %{"attempts" => n, "keys" => keys} = doc, key, opts)
       when is_integer(n) and n >= 0 and is_list(keys) and length(keys) == n do
    is_nil(doc["pending"]) and doc["stopped"] != true and key not in keys and
      n < opts[:max_evaluations] and Scorer.budget_allows?(ctx.session, doc, opts) and
      JobBudget.check(ctx[:job_budget], opts[:reservation_per_call_usd], 2) == :ok
  end

  defp allowed?(_, _, _, _), do: false

  defp settle(session, claim, ledger, result, usage, ms) do
    counts =
      case result do
        {:ok, fields} ->
          Enum.frequencies_by(fields, fn
            {_, {:span, _, _}} -> "supported"
            {_, status} -> Atom.to_string(status)
          end)

        :skip ->
          %{}
      end

    value = %{
      "keys" => [claim.value["pending"] | ledger["keys"]],
      "attempts" => ledger["attempts"] + 1,
      "latency_ms" => ms,
      "outcomes" => counts,
      "spent_usd" => Scorer.cumulative_cost(ledger, usage),
      "stopped" => result == :skip
    }

    case Session.put_document(session, @namespace, claim.revision, value,
           charge: :settle,
           usage: usage
         ) do
      {:ok, _} -> result
      _ -> :skip
    end
  end

  @doc "Check a typed reply without I/O. No value escapes from an uncertain field."
  @spec validate(state :: String.t(), fields :: map(), reply :: term(), model :: String.t()) ::
          result()
  def validate(
        state,
        fields,
        %{
          "model" => model,
          "truncated" => false,
          "usage" => %{"input_tokens" => input, "output_tokens" => output},
          "answers" => answers
        },
        model
      )
      when is_binary(model) and map_size(answers) == map_size(fields) and is_integer(input) and
             input >= 0 and is_integer(output) and output >= 0 do
    if valid_input?(state, fields) and
         Enum.all?(fields, fn {key, _} -> Map.has_key?(answers, key) end) do
      chars = String.codepoints(state)

      {:ok,
       Map.new(fields, fn {key, spec} -> {key, field(chars, spec["type"], answers[key])} end)}
    else
      :skip
    end
  end

  def validate(_, _, _, _), do: :skip

  @doc false
  @spec valid_input?(state :: String.t(), fields :: map()) :: boolean()
  def valid_input?(state, fields)
      when is_binary(state) and byte_size(state) in 1..16_000 and map_size(fields) in 1..8 do
    String.valid?(state) and
      Enum.all?(fields, fn
        {key, %{"type" => type, "instructions" => text} = spec}
        when is_binary(key) and map_size(spec) == 2 and type in ["number", "text"] and
               is_binary(text) and byte_size(text) in 1..500 ->
          key =~ ~r/\A[a-z][a-z0-9_]{0,47}\z/ and String.valid?(text)

        _ ->
          false
      end)
  end

  def valid_input?(_, _), do: false

  @doc false
  @spec candidate(source :: String.t(), type :: String.t(), value :: term(), span :: term()) ::
          field()
  def candidate(source, type, value, span),
    do: classify(String.codepoints(source), type, value, span, 0)

  defp field(chars, type, %{
         "valid" => true,
         "complete" => true,
         "type" => type,
         "value" => value,
         "confidence" => c,
         "p_null" => p,
         "span" => span
       })
       when is_number(c) and c >= 0.8 and c <= 1 and is_number(p) and p >= 0 and p <= 1 do
    classify(chars, type, value, span, p)
  end

  defp field(_, _, _), do: :uncertain

  defp classify(_chars, _type, nil, nil, p) when p >= 0.8, do: :absent

  defp classify(chars, "text", value, span, p) when p <= 0.2 and is_binary(value),
    do: literal(chars, span, value)

  defp classify(chars, "number", value, span, p) when p <= 0.2 and is_integer(value),
    do: literal(chars, span, value)

  defp classify(_, _, _, _, _), do: :uncertain

  defp literal(chars, [i, j] = span, value)
       when is_integer(i) and i >= 0 and is_integer(j) and
              (j - i) in 1..256 and j <= length(chars) do
    raw = Enum.slice(chars, i, j - i) |> Enum.join()
    left = if i == 0, do: "", else: Enum.at(chars, i - 1)
    right = Enum.at(chars, j, "")

    if raw == to_string(value) and String.trim(raw) != "" and
         whole?(chars, span, left, right, value) do
      {:span, value, span}
    else
      :uncertain
    end
  end

  defp literal(_, _, _), do: :uncertain

  defp whole?(chars, [i, j], left, right, value) do
    not (is_integer(value) and left == ".") and
      not boundary?(left, value, chars, i - 2) and not boundary?(right, value, chars, j + 1)
  end

  # The separator can be punctuation at the end of a sentence or inside
  # a number. A leading decimal point is handled above, even without a
  # digit on the other side. Never turn a signed loss into a positive count.
  defp boundary?(c, value, chars, other)
       when is_integer(value) and
              c in [".", ",", " ", "'", "’", "\u202F", "\u00A0", "\u2009", "٬", "٫"] do
    other >= 0 and Enum.at(chars, other, "") =~ ~r/\p{N}/u
  end

  defp boundary?(c, value, _, _),
    do: c =~ ~r/[\p{L}\p{N}\p{M}_-]/u or (is_integer(value) and c in ["+", "−", "－", "＋"])
end
