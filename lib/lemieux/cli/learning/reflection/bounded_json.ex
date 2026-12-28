defmodule Lemieux.CLI.Learning.Reflection.BoundedJSON do
  @moduledoc false

  @typep decoded :: {:ok, term(), non_neg_integer()} | :error
  @typep decoder :: (term() -> decoded() | {:error, atom()})

  # Each codec interprets its own references. Account for the expanded children,
  # delimiters and separators here before adding a child to the container.
  @doc "Decodes a JSON value and counts its encoded bytes after expansion."
  @spec decode(value :: term(), limit :: pos_integer(), child :: decoder()) :: decoded()
  def decode(value, limit, child) when is_map(value),
    do: object(Map.to_list(value), limit, child)

  def decode(items, limit, child) when is_list(items) do
    initial = {:ok, [], 2 + max(0, length(items) - 1)}

    items
    |> Enum.reduce_while(initial, fn item, {:ok, values, size} ->
      with {:ok, decoded, bytes} <- child.(item),
           true <- size + bytes <= limit do
        {:cont, {:ok, [decoded | values], size + bytes}}
      else
        _invalid -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, values, size} -> {:ok, Enum.reverse(values), size}
      :error -> :error
    end
  end

  def decode(value, limit, _child)
      when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
      do: sized(value, limit)

  def decode(_value, _limit, _child), do: :error

  @doc "Checks escaped key-value pairs for malformed entries and duplicate keys."
  @spec escaped_object(pairs :: term(), limit :: pos_integer(), child :: decoder()) :: decoded()
  def escaped_object(pairs, limit, child) do
    with true <- is_list(pairs),
         true <- Enum.all?(pairs, &match?([key, _] when is_binary(key), &1)),
         tuples = Enum.map(pairs, fn [key, item] -> {key, item} end),
         true <- length(tuples) == MapSet.size(MapSet.new(tuples, &elem(&1, 0))) do
      object(tuples, limit, child)
    else
      _invalid -> :error
    end
  end

  @doc "Decodes object fields and includes their keys and punctuation in the byte count."
  @spec object(pairs :: [{term(), term()}], limit :: pos_integer(), child :: decoder()) ::
          decoded()
  def object(pairs, limit, child) do
    initial = {:ok, %{}, 2 + max(0, length(pairs) - 1)}

    Enum.reduce_while(pairs, initial, fn {key, item}, {:ok, values, size} ->
      with true <- is_binary(key),
           {:ok, decoded, bytes} <- child.(item),
           total = size + byte_size(JSON.encode!(key)) + 1 + bytes,
           true <- total <= limit do
        {:cont, {:ok, Map.put(values, key, decoded), total}}
      else
        _invalid -> {:halt, :error}
      end
    end)
  end

  @doc "Counts a referenced string, rejecting missing and non-string entries."
  @spec text(value :: term(), limit :: pos_integer()) :: decoded()
  def text(value, limit) when is_binary(value), do: sized(value, limit)
  def text(_invalid, _limit), do: :error

  @doc "Checks an expanded value against the byte limit."
  @spec sized(value :: term(), limit :: pos_integer()) :: decoded()
  def sized(value, limit) do
    size = byte_size(JSON.encode!(value))
    if size <= limit, do: {:ok, value, size}, else: :error
  end
end
