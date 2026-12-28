defmodule Lemieux.Result do
  @moduledoc false

  @doc "Maps in order, stopping at the first error and returning it unchanged."
  @spec traverse(items :: [a], step :: (a -> {:ok, b} | {:error, reason})) ::
          {:ok, [b]} | {:error, reason}
        when a: term(), b: term(), reason: term()
  def traverse(items, step) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case step.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end
end
