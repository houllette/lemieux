defmodule Lemieux.Providers.ReqLLM.PriceBands do
  @moduledoc false

  # Only the standard, direct USD tariffs whose full-request components
  # describe both sides of a single input boundary. A flat base price, a
  # marginal rate or an unresolved extra condition cannot establish a cliff.
  alias Lemieux.Compaction.Price

  @meters %{
    "input_tokens" => :input_per_million,
    "output_tokens" => :output_per_million,
    "cache_read_tokens" => :cached_input_per_million,
    "cache_write_tokens" => :cache_write_per_million
  }

  @doc "Derives compaction price bands from the model's published rates."
  @spec from_model(model :: LLMDB.Model.t()) :: [Price.band()]
  def from_model(%{provider: provider, pricing: %{currency: "USD", components: rows}} = model)
      when provider in [:openai, :google] and is_list(rows) do
    rows
    |> Enum.reduce_while(%{}, &add_component/2)
    |> bands(model.cost)
  end

  def from_model(_model), do: []

  defp add_component(%{kind: kind}, acc) when kind in ["storage", "tool"], do: {:cont, acc}

  defp add_component(%{kind: "other", id: id}, acc)
       when id in ~w(pricing.batch pricing.flex pricing.fast pricing.priority pricing.data_residency),
       do: {:cont, acc}

  defp add_component(
         %{
           kind: "token",
           unit: "token",
           per: 1_000_000,
           charge_scope: "full_request",
           rate: rate,
           applies_when: condition
         } = row,
         acc
       )
       when is_number(rate) and rate >= 0 and is_map(condition) do
    with true <- Map.get(row, :mode) in [nil, "standard"],
         {:ok, field} <- Map.fetch(@meters, meter(row)),
         {side, limit} <- boundary(condition),
         band = Map.get(acc, side, %{up_to: limit}),
         true <- band.up_to == limit and not Map.has_key?(band, field) do
      {:cont, Map.put(acc, side, Map.put(band, field, rate))}
    else
      _ambiguous -> {:halt, nil}
    end
  end

  defp add_component(_unsupported, _acc), do: {:halt, nil}

  # Older catalog rows identify the meter only in the component id.
  defp meter(%{meter: meter}) when is_binary(meter), do: meter
  defp meter(%{id: "token." <> id}), do: hd(String.split(id, ".", parts: 2)) <> "_tokens"
  defp meter(_row), do: nil

  defp boundary(condition) do
    with [{key, bound}] when key in [:input_tokens, "input_tokens"] and is_map(bound) <-
           Map.to_list(condition),
         [{op, limit}] when is_integer(limit) and limit > 0 <- Map.to_list(bound),
         true <- op in [:gt, "gt", :lte, "lte"] do
      {if(op in [:gt, "gt"], do: :high, else: :low), limit}
    else
      _unsupported -> nil
    end
  end

  defp bands(
         %{
           low: %{up_to: limit, input_per_million: input} = low,
           high: %{up_to: limit, input_per_million: higher} = high
         },
         cost
       )
       when higher > input do
    writes? =
      is_number(cost[:cache_write]) or Map.has_key?(low, :cache_write_per_million) or
        Map.has_key?(high, :cache_write_per_million)

    if complete?(low, writes?) and complete?(high, writes?),
      do: [low, %{high | up_to: nil}],
      else: []
  end

  defp bands(_invalid, _cost), do: []

  defp complete?(band, writes?) do
    Map.has_key?(band, :output_per_million) and Map.has_key?(band, :cached_input_per_million) and
      (not writes? or Map.has_key?(band, :cache_write_per_million))
  end
end
