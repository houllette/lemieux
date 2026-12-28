defmodule Lemieux.Usage do
  @moduledoc """
  The stable, JSON-shaped usage contract emitted by a session.

  Providers do not agree on names for cache tokens or cost, and `req_llm` may
  add provider-specific fields over time. Lemieux preserves those fields while
  guaranteeing these string-keyed ones:

    * `"input_tokens"` and `"output_tokens"` — non-negative token counts.
    * `"cache_read_tokens"` and `"cache_write_tokens"` — non-negative token
      counts, zero when the provider reported none.
    * `"cost_usd"` — the request cost as a number, or `nil` when pricing is
      unavailable. Unknown cost is never represented as zero.
      `"cost_basis": "api_equivalent"` marks an illustrative subscription
      comparison, not a cash charge; `"cost_reference"` identifies its tariff.
    * `"cache_reporting"` — optional read/write availability facts. Missing
      historical zero counts cannot establish that a provider reported zero.
    * `"model"` — the model specification used for the request.

  The full map remains attached to the assistant entry and is also emitted as
  `{:usage, usage}`. Hosts can depend on the keys above without depending on a
  provider library's response shape.
  """

  @type t :: %{required(String.t()) => term()}

  @doc "Returns a zero-valued aggregate suitable for folding request usage."
  @spec empty() :: t()
  def empty do
    %{
      "input_tokens" => 0,
      "output_tokens" => 0,
      "cache_read_tokens" => 0,
      "cache_write_tokens" => 0,
      "cost_usd" => 0.0
    }
  end

  @doc "Adds two usage values. Any unmeasured request makes aggregate cost unmeasured."
  @spec add(left :: map(), right :: map()) :: t()
  def add(left, right) when is_map(left) and is_map(right) do
    empty()
    |> Map.put("input_tokens", input_count(left) + input_count(right))
    |> add_count(left, right, "output_tokens")
    |> add_count(left, right, "cache_read_tokens")
    |> add_count(left, right, "cache_write_tokens")
    |> Map.put("cost_usd", add_cost(cost_usd(left), cost_usd(right)))
    |> reporting(left, right)
    |> cost_basis(left, right)
  end

  # Delegated results are summed again at the group boundary. Preserve
  # missing meters through both folds, even when other requests reported
  # nonzero counts.
  defp reporting(total, left, right) do
    missing =
      for key <- ~w(input output),
          missing?(left["usage_reported"], key) or missing?(right["usage_reported"], key),
          into: %{},
          do: {key, false}

    if map_size(missing) == 0, do: total, else: Map.put(total, "usage_reported", missing)
  end

  defp missing?(false, _key), do: true
  defp missing?(flags, key) when is_map(flags), do: flags[key] == false
  defp missing?(_flags, _key), do: false

  defp cost_basis(total, left, right) do
    bases = Enum.flat_map([left, right], &usage_bases/1)

    if "api_equivalent" in bases,
      do:
        Map.put(total, "cost_basis", if("metered" in bases, do: "mixed", else: "api_equivalent")),
      else: total
  end

  defp usage_bases(%{"cost_basis" => "api_equivalent"}), do: ["api_equivalent"]
  defp usage_bases(%{"cost_basis" => "mixed"}), do: ["api_equivalent", "metered"]
  defp usage_bases(usage), do: if(cost_usd(usage) in [nil, 0, 0.0], do: [], else: ["metered"])

  @doc "Sums request usage values into one aggregate."
  @spec sum(usages :: Enumerable.t()) :: t()
  def sum(usages), do: Enum.reduce(usages, empty(), &add(&2, &1))

  @doc "Normalises a provider usage map into Lemieux's public contract."
  @spec normalize(usage :: map(), model :: String.t()) :: t()
  def normalize(usage, model) when is_map(usage) and is_binary(model) do
    usage = json(usage)

    usage
    # Preserve availability before compatibility counters fill missing input
    # with zero. Otherwise the UI cannot distinguish a measured zero from a
    # provider that never reported the parent's context position (#158).
    |> Map.put_new("usage_reported", %{
      "input" => reported_count?(usage["input_tokens"]),
      "output" => reported_count?(usage["output_tokens"])
    })
    |> Map.put("input_tokens", count(usage, ["input_tokens"]))
    |> Map.put("output_tokens", count(usage, ["output_tokens"]))
    |> Map.put(
      "cache_read_tokens",
      count(usage, ["cache_read_tokens", "cached_tokens", "cache_read_input_tokens"])
    )
    |> Map.put(
      "cache_write_tokens",
      count(usage, ["cache_write_tokens", "cache_creation_tokens", "cache_creation_input_tokens"])
    )
    |> Map.put("cost_usd", cost(usage))
    |> Map.put("model", model)
  end

  @doc """
  Cache coverage and token-weighted read share for individual request usages.
  A synthesized zero is not a measurement. Incomplete slices have no ratio.
  """
  @spec cache_summary(usages :: [map()]) :: map()
  def cache_summary(usages) do
    # This is also used when rendering context for an entire transcript.
    # Avoid repricing and recursively converting every provider usage map.
    {reads, full} =
      Enum.reduce(usages, {0, 0}, fn usage, {reads, full} ->
        read = nonnegative(usage, "cache_read_tokens")
        write = nonnegative(usage, "cache_write_tokens")
        {reads + read, full + input_count(usage) + read + write}
      end)

    covered = Enum.count(usages, &cache_reported?(&1, "read"))
    requests = length(usages)
    complete = covered == requests and full > 0 and Enum.all?(usages, &input_known?/1)

    %{
      "requests" => requests,
      "read_reported" => covered,
      "write_reported" => Enum.count(usages, &cache_reported?(&1, "write")),
      "read_share" => if(complete, do: reads / full)
    }
  end

  @doc false
  @spec cache_reported?(usage :: map(), meter :: String.t()) :: boolean()
  def cache_reported?(usage, meter) do
    key = "cache_" <> meter <> "_tokens"
    alias_key = if meter == "read", do: "cached_tokens", else: "cache_creation_tokens"

    (is_map(usage["cache_reporting"]) and usage["cache_reporting"][meter] == true) or
      (is_map(usage["usage_reported"]) and usage["usage_reported"]["cache_" <> meter] == true) or
      count(usage, [key, alias_key, native_count(meter)]) > 0 or
      Enum.any?(["input_tokens_details", "prompt_tokens_details"], fn field ->
        details = usage[field]
        is_map(details) and (reported_count?(details[key]) or reported_count?(details[alias_key]))
      end)
  end

  defp native_count("read"), do: "cache_read_input_tokens"
  defp native_count("write"), do: "cache_creation_input_tokens"

  defp input_known?(usage) do
    reported_count?(usage["input_tokens"]) and usage["billing_usage_complete"] != false and
      usage["usage_reported"] != false and
      not match?(%{"input" => false}, usage["usage_reported"])
  end

  @doc "Returns the measured USD cost, or `nil` when it was not measured."
  @spec cost_usd(usage :: map()) :: number() | nil
  def cost_usd(usage) when is_map(usage) do
    cost(json(usage))
  end

  # Older usage maps lack flags. The caller still checks the actual counts.
  @doc false
  @spec reported?(usage :: map()) :: boolean()
  def reported?(usage) do
    case Map.get(usage, "usage_reported") do
      %{} = flags -> Map.get(flags, "input") != false and Map.get(flags, "output") != false
      reported -> reported in [nil, true]
    end
  end

  defp add_count(total, left, right, key) do
    Map.put(total, key, nonnegative(left, key) + nonnegative(right, key))
  end

  defp input_count(usage) do
    input = nonnegative(usage, "input_tokens")

    if Map.get(usage, "input_includes_cached") in [true, "true"] or
         Map.get(usage, :input_includes_cached) == true do
      max(
        input - nonnegative(usage, "cache_read_tokens") -
          nonnegative(usage, "cache_write_tokens"),
        0
      )
    else
      input
    end
  end

  defp nonnegative(usage, key) do
    case Map.get(usage, key) || Map.get(usage, count_atom(key)) do
      value when is_integer(value) and value >= 0 -> value
      value when is_float(value) and value >= 0 -> trunc(value)
      _unknown -> 0
    end
  end

  defp count_atom("input_tokens"), do: :input_tokens
  defp count_atom("output_tokens"), do: :output_tokens
  defp count_atom("cache_read_tokens"), do: :cache_read_tokens
  defp count_atom("cache_write_tokens"), do: :cache_write_tokens

  defp add_cost(left, right) when is_number(left) and is_number(right), do: left + right
  defp add_cost(_left, _right), do: nil

  defp count(usage, keys) do
    Enum.find_value(keys, 0, fn key ->
      case Map.get(usage, key) do
        value when is_integer(value) and value >= 0 -> value
        _other -> nil
      end
    end)
  end

  defp reported_count?(value), do: is_integer(value) and value >= 0

  defp cost(usage) do
    direct = Map.get(usage, "cost_usd") || Map.get(usage, "total_cost")
    nested = get_in(usage, ["cost", "total"])

    case direct || nested do
      value when is_number(value) -> value
      _unknown -> nil
    end
  end

  defp json(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), json(value)} end)

  defp json(list) when is_list(list), do: Enum.map(list, &json/1)
  defp json(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> Enum.map(&json/1)
  defp json(value) when is_boolean(value) or is_nil(value), do: value
  defp json(value) when is_atom(value), do: Atom.to_string(value)
  defp json(value), do: value
end
