defmodule Lemieux.A2A.ProtoJSON do
  @moduledoc false

  alias Lemieux.A2A.{Bindings, CanonicalJSON, Proto}

  # Duplicate keys are ambiguous across JSON implementations, especially in
  # signed cards. Check before the decoder has discarded either occurrence.
  @doc "Decodes a JSON payload for conversion against the binding schema."
  @spec decode(data :: binary()) :: {:ok, term()} | {:error, :json}
  def decode(data) do
    decoders = [
      object_start: fn _ -> %{} end,
      object_push: &insert/3,
      object_finish: fn fields, acc -> {fields, acc} end
    ]

    case JSON.decode(data, :ok, decoders) do
      {json, :ok, ""} -> {:ok, json}
      _ -> {:error, :json}
    end
  catch
    :duplicate -> {:error, :json}
  end

  defp insert(key, value, fields) when not is_map_key(fields, key),
    do: Map.put(fields, key, value)

  defp insert(_, _, _), do: throw(:duplicate)

  @doc "Converts the input parameters for an A2A operation."
  @spec input(operation :: atom(), params :: term()) :: tuple()
  def input(operation, params), do: convert(Bindings.operations()[operation].input, params, :read)

  @doc "Converts the result using the operation's response type."
  @spec output(operation :: atom(), fields :: term()) :: tuple()
  def output(:card, fields), do: convert(Proto.AgentCard, fields, :read)
  def output(op, fields), do: convert(Bindings.operations()[op].output, fields, :read)

  @doc "Identifies equivalent messages across bindings for replay detection."
  @spec fingerprint(message :: map()) :: String.t()
  def fingerprint(message) do
    # A replay can change bindings. A repeated field with no entries,
    # unpadded bytes and a Struct number rendered as 1.0 instead of 1
    # must still identify the same accepted message.
    with {:ok, normalized} <- convert(Proto.Message, message, :fingerprint),
         {:ok, bytes} <- CanonicalJSON.encode(normalized) do
      Lemieux.Contract.sha256(bytes)
    else
      # Keep exact large integers even outside JCS's safe numeric domain.
      _ -> Lemieux.Contract.digest(message)
    end
  end

  @doc "Converts an agent card for signing, restoration or validation."
  @spec card(fields :: map(), mode :: :sign | :restore | :validate) :: tuple()
  def card(fields, mode), do: convert(Proto.AgentCard, fields, mode)

  defp convert(type, fields, mode) do
    {:ok, visit(type, fields, mode)}
  catch
    :invalid -> {:error, "invalid or ambiguous ProtoJSON fields"}
  end

  # The descriptor tells us exactly where field names have meaning. The keys
  # of a Struct, Value, map or unknown extension are application data.
  defp visit(:bytes, raw, :fingerprint) when is_binary(raw) do
    case Base.decode64(raw, padding: false) do
      {:ok, bytes} ->
        Base.encode64(bytes)

      :error ->
        case Base.url_decode64(raw, padding: false) do
          {:ok, bytes} -> Base.encode64(bytes)
          :error -> throw(:invalid)
        end
    end
  end

  defp visit(:value, value, _), do: value
  defp visit(:object, value, _) when is_map(value), do: value
  defp visit(:bool, value, _) when is_boolean(value), do: value
  defp visit(:int32, value, _) when value in -2_147_483_648..2_147_483_647, do: value

  defp visit(:int32, value, mode) when is_binary(value) and byte_size(value) <= 11 do
    case Integer.parse(value) do
      {n, ""} -> visit(:int32, n, mode)
      _ -> throw(:invalid)
    end
  end

  defp visit(type, value, _)
       when type in [:string, :bytes, :enum, :timestamp] and is_binary(value), do: value

  defp visit({:list, type}, list, mode) when is_list(list),
    do: Enum.map(list, &visit(type, &1, mode))

  defp visit({:map, type}, fields, mode) when is_map(fields),
    do: Map.new(fields, fn {key, value} -> {key, visit(type, value, mode)} end)

  defp visit(type, fields, mode)
       when is_atom(type) and
              type not in [:string, :bytes, :enum, :timestamp, :bool, :int32, :object] and
              is_map(fields) do
    schema = Bindings.fields(type)
    fields = Enum.reduce(schema, fields, &field(&1, &2, mode))
    if mode in [:sign, :validate], do: check_union(schema, fields)
    fields
  end

  defp visit(_, _, _), do: throw(:invalid)

  defp check_union(schema, fields) do
    keys = for {key, _, :oneof, _} <- schema, do: key
    if keys != [] and map_size(Map.take(fields, keys)) != 1, do: throw(:invalid)
  end

  defp field({key, original, presence, type}, fields, mode) do
    fields = rename(fields, key, original, mode)

    case Map.fetch(fields, key) do
      :error ->
        absent(fields, key, presence, type, mode)

      {:ok, nil} when type != :value and mode == :read ->
        Map.delete(fields, key)

      {:ok, value} ->
        item = visit(type, value, mode)

        if mode in [:sign, :fingerprint] and presence == :implicit and item == default(type),
          do: Map.delete(fields, key),
          else: Map.put(fields, key, item)
    end
  end

  defp rename(fields, key, original, mode)
       when original != nil and is_map_key(fields, original) do
    if mode != :read or Map.has_key?(fields, key), do: throw(:invalid)
    {value, rest} = Map.pop!(fields, original)
    Map.put(rest, key, value)
  end

  defp rename(fields, _, _, _), do: fields

  defp absent(fields, key, :required, type, :restore), do: Map.put(fields, key, default(type))
  defp absent(_, _, :required, _, mode) when mode in [:sign, :validate], do: throw(:invalid)
  defp absent(fields, _, _, _, _), do: fields

  defp default(:string), do: ""
  defp default(:bool), do: false
  defp default({:list, _}), do: []
  defp default({:map, _}), do: %{}
  defp default(_), do: nil
end
