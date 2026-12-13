defmodule LemieuxSystemOneCompaction.Economics do
  @moduledoc """
  A one-request estimate for a single generative model. Everything after
  the first changed byte could lose its prefix discount. Charge the whole
  last observed cache benefit against the proposed savings, and give no
  prefill credit for cached tokens. Include recent writes when the prepared
  history still matches, even before a provider reports its first read.
  With missing read reporting use the previous input as the at-risk prefix.

  Before asking for scores, try eliding every candidate and use the host's
  scorer estimates. After scoring use only the selected savings, measured
  latency and valued usage. Reject unknown prices. Neither check prices
  future reuse, network variability, recovery reads or a change of tariff.
  """
  alias Lemieux.Context.Forecast
  alias Lemieux.{Request, Usage}

  @fields ~w(input_per_million cached_input_per_million prefill_ms_per_1k scorer_ms scorer_usd)

  @doc false
  @spec validate!(policy :: map() | :auto | nil) :: :ok
  def validate!(:auto), do: :ok
  def validate!(nil), do: :ok

  def validate!(policy) do
    unless is_map(policy) and map_size(policy) == length(@fields) + 1 and
             is_binary(policy["model"]) and String.trim(policy["model"]) != "" and
             Enum.all?(@fields, &(is_number(policy[&1]) and policy[&1] >= 0)) and
             policy["cached_input_per_million"] <= policy["input_per_million"] do
      raise ArgumentError,
            ":economics requires a model, input and cache rates, prefill and scorer estimates"
    end

    :ok
  end

  @doc false
  @spec worthwhile?(
          request :: Request.t(),
          saved :: integer(),
          policy :: map() | :auto | nil,
          charge :: :forecast | {number() | nil, non_neg_integer()}
        ) :: boolean()
  def worthwhile?(_request, _saved, nil, _charge), do: true

  # Without host-specific rates and timings, require a reduction even
  # if the first changed byte invalidates the entire reusable prefix.
  # Never assume a hit when the request no longer matches its snapshot.
  def worthwhile?(request, saved, :auto, _charge),
    do: saved > Forecast.reusable_tokens(request, request.entries)

  def worthwhile?(request, saved, policy, :forecast) do
    worthwhile?(request, saved, policy, {policy["scorer_usd"], policy["scorer_ms"]})
  end

  def worthwhile?(
        %Request{model: model} = request,
        saved,
        %{"model" => model} = policy,
        {usd, ms}
      )
      when is_number(usd) do
    cached = cache_at_risk(request)
    rate = policy["input_per_million"]
    discount = rate - policy["cached_input_per_million"]

    saved * rate - cached * discount > usd * 1_000_000 and
      (saved - cached) * policy["prefill_ms_per_1k"] > ms * 1_000
  end

  def worthwhile?(_request, _saved, _policy, _charge), do: false

  defp cache_at_risk(request) do
    request.entries
    |> Enum.reverse()
    |> Enum.find_value(0, fn
      %{type: :assistant, usage: usage} when is_map(usage) ->
        if usage["model"] in [nil, request.model] do
          cache_read(usage, request)
        else
          0
        end

      _ ->
        nil
    end)
  end

  defp cache_read(%{"cache_reporting" => %{"read" => true}, "cache_read_tokens" => n}, request)
       when is_integer(n) and n >= 0 do
    # The forecast already includes reads. Retain the existing protection
    # for observed hits even if a legacy transcript cannot prove a match.
    max(n, Forecast.reusable_tokens(request, request.entries))
  end

  defp cache_read(usage, _request) do
    # Some routes include cached tokens in input, others report them
    # separately. Usage.sum/1 puts both into disjoint buckets.
    counts = Usage.sum([usage])
    counts["input_tokens"] + counts["cache_read_tokens"] + counts["cache_write_tokens"]
  end
end
