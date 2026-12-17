if Code.ensure_loaded?(Protobuf) do
  defmodule Lemieux.A2A.ProtoCodec do
    @moduledoc false
    alias Lemieux.A2A.{Proto, Status}
    @type_url "type.googleapis.com/google.rpc.ErrorInfo"

    @spec pack(type :: module(), fields :: map()) :: {:ok, binary()} | {:error, :encode}
    def pack(type, fields) do
      case Protobuf.JSON.from_decoded(fields, type, ignore_unknown_fields: true) do
        {:ok, message} -> {:ok, Protobuf.encode(message)}
        _ -> {:error, :encode}
      end
    rescue
      _ -> {:error, :encode}
    end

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

    @spec pack_status(status :: map()) :: {:ok, binary()} | {:error, :encode}
    def pack_status(%{"code" => code, "message" => message, "details" => [info]}) do
      with {:ok, bytes} <- pack(Proto.ErrorInfo, Map.delete(info, "@type")) do
        detail = struct!(Google.Protobuf.Any, type_url: @type_url, value: bytes)
        status = struct!(Proto.Status, code: code, message: message, details: [detail])
        {:ok, Protobuf.encode(status)}
      end
    end

    # Never resolve arbitrary peer-supplied Any type URLs to BEAM modules.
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
