if Code.ensure_loaded?(Protobuf) do
  defmodule Lemieux.A2A.ProtoCodec do
    @moduledoc false
    alias Lemieux.A2A.{Proto, Status}
    @type_url "type.googleapis.com/google.rpc.ErrorInfo"

    @doc "Encodes JSON fields as a binary protobuf message."
    @spec pack(type :: module(), fields :: map()) :: {:ok, binary()} | {:error, :encode}
    def pack(type, fields) do
      case Protobuf.JSON.from_decoded(fields, type, ignore_unknown_fields: true) do
        {:ok, message} -> {:ok, message |> restore_null_parts(fields) |> Protobuf.encode()}
        _ -> {:error, :encode}
      end
    rescue
      _ -> {:error, :encode}
    end

    # protobuf 0.17.1 skips nil oneof members, including google.protobuf.Value.
    # A2A Part.data explicitly includes null. Follow only paths to a Part,
    # never arbitrary maps in metadata, and leave a missing oneof missing.
    defp restore_null_parts(%Proto.Part{content: nil} = part, %{"data" => nil}) do
      null = %Google.Protobuf.Value{kind: {:null_value, :NULL_VALUE}}
      %{part | content: {:data, null}}
    end

    defp restore_null_parts(%{payload: {tag, data}} = wrapper, fields) do
      name =
        case tag do
          :artifact_update -> "artifactUpdate"
          :status_update -> "statusUpdate"
          _ -> Atom.to_string(tag)
        end

      original = Map.get(fields, name, fields[Atom.to_string(tag)])
      %{wrapper | payload: {tag, restore_null_parts(data, original)}}
    end

    defp restore_null_parts(message, fields) when is_struct(message) and is_map(fields) do
      Enum.reduce(~w(tasks status message history artifacts artifact parts)a, message, fn key,
                                                                                          acc ->
        case {Map.get(acc, key), fields[Atom.to_string(key)]} do
          {values, list} when is_list(values) and is_list(list) ->
            Map.put(acc, key, Enum.zip_with(values, list, &restore_null_parts/2))

          {child, original} when is_struct(child) and is_map(original) ->
            Map.put(acc, key, restore_null_parts(child, original))

          _ ->
            acc
        end
      end)
    end

    defp restore_null_parts(message, _), do: message

    @doc "Decodes a binary protobuf message to its JSON field representation."
    @spec unpack(type :: module(), data :: binary()) :: {:ok, map()} | {:error, :decode}
    def unpack(type, data) do
      # to_encodable leaves enum values as atoms. Complete the ProtoJSON
      # conversion before validating alongside the two JSON bindings.
      case data |> Protobuf.decode(type) |> Protobuf.JSON.to_encodable() do
        {:ok, map} -> {:ok, map |> JSON.encode!() |> JSON.decode!()}
        _ -> {:error, :decode}
      end
    rescue
      _ -> {:error, :decode}
    end

    @doc "Packs the status code, message and details for a gRPC response."
    @spec pack_status(status :: map()) :: {:ok, binary()} | {:error, :encode}
    def pack_status(%{"code" => code, "message" => message, "details" => [info]}) do
      with {:ok, bytes} <- pack(Proto.ErrorInfo, Map.delete(info, "@type")) do
        detail = struct!(Google.Protobuf.Any, type_url: @type_url, value: bytes)
        status = struct!(Proto.Status, code: code, message: message, details: [detail])
        {:ok, Protobuf.encode(status)}
      end
    end

    # Never resolve arbitrary peer-supplied Any type URLs to BEAM modules.
    @doc "Extracts the A2A error reason from encoded status details when present."
    @spec unpack_reason(data :: binary()) :: String.t() | nil
    def unpack_reason(data) do
      data
      |> Protobuf.decode(Proto.Status)
      |> Map.fetch!(:details)
      |> Enum.find_value(fn
        %{type_url: @type_url, value: bytes} ->
          case unpack(Proto.ErrorInfo, bytes) do
            {:ok, info} -> Status.reason([Map.put(info, "@type", @type_url)])
            _ -> nil
          end

        _ ->
          nil
      end)
    rescue
      _ -> nil
    end
  end
end
