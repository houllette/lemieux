defmodule Lemieux.CLI.Learning.Reflection.CitationIndex do
  @moduledoc false

  @doc "Indexes entries at their escaped JSON pointers in the encoded tree."
  @spec entries(root :: map(), shape :: (term() -> term())) :: [map()]
  def entries(root, shape), do: walk(root, "", shape)

  defp walk(value, prefix, shape) when is_map(value) or is_list(value) do
    entry = indexed(shape.(value), prefix)

    children =
      if is_map(value),
        do: Map.to_list(value),
        else: Enum.with_index(value, fn child, n -> {to_string(n), child} end)

    entry ++
      Enum.flat_map(children, fn {key, child} ->
        escaped = key |> String.replace("~", "~0") |> String.replace("/", "~1")
        walk(child, prefix <> "/" <> escaped, shape)
      end)
  end

  defp walk(_value, _prefix, _shape), do: []

  defp indexed(%{"type" => type, "id" => id} = value, prefix)
       when is_binary(type) and is_binary(id),
       do: [
         %{"pointer" => prefix, "type" => type, "entry_id" => id, "original_seq" => value["seq"]}
       ]

  defp indexed(_value, _prefix), do: []
end
