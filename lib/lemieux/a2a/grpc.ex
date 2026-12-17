defmodule Lemieux.A2A.GRPC do
  @moduledoc """
  A2A service binding for a host's gRPC listener. Mount the methods under
  `lf.a2a.v1.A2AService`. Pass a decoded ProtoJSON map to `dispatch/4` or
  a single unframed protobuf message to `handle/4`. The host supplies the
  authenticated principal, tenant's server, metadata, size limits and TLS.

  A successful stream begins with the returned response. For each subsequent
  mailbox update, encode `Lemieux.A2A.SSE.response/2` with `encode/3` and
  direction `:output`. Close the subscription on disconnect. For an error,
  set the gRPC status code and use `encode_status/1` for the binary
  `grpc-status-details-bin` trailer. Binary operations require the optional
  `:protobuf` dependency. No listener is started by Lemieux.
  """
  alias Lemieux.A2A.{Bindings, Handler, JSONRPC, Status}

  @type direction :: :input | :output
  @type result :: {:ok, map()} | {:error, map()}

  @doc "Runs a ProtoJSON request and returns the first response or a google.rpc.Status map."
  @spec dispatch(
          method :: String.t(),
          params :: map(),
          metadata :: Enumerable.t(),
          opts :: keyword()
        ) :: result()
  def dispatch(method, params, metadata, opts) do
    with {:ok, operation} <- lookup(method),
         true <- is_binary(opts[:principal]) and opts[:principal] != "",
         {:ok, result} <-
           Handler.request(operation, params, Handler.service_options(metadata, opts)) do
      {:ok, result}
    else
      false -> error("Unauthenticated", "host authentication required")
      :error -> error("MethodNotFound", "unknown gRPC method")
      {:error, name, reason} -> error(name, reason)
    end
  end

  @doc "Runs a binary request and returns a binary response or a google.rpc.Status map."
  @spec handle(
          method :: String.t(),
          payload :: binary(),
          metadata :: Enumerable.t(),
          opts :: keyword()
        ) ::
          {:ok, binary()} | {:error, map()}
  def handle(method, payload, metadata, opts) do
    with {:ok, operation} <- lookup(method),
         {:ok, params} <- decode(operation, :input, payload),
         {:ok, result} <- dispatch(method, params, metadata, opts),
         {:ok, bytes} <- encode(operation, :output, result) do
      {:ok, bytes}
    else
      :error -> error("MethodNotFound", "unknown gRPC method")
      {:error, :unavailable} -> error("UnsupportedOperation", "protobuf unavailable")
      {:error, :decode} -> error("InvalidParams", "invalid request message")
      {:error, :encode} -> error("InvalidAgentResponse", "invalid response message")
      {:error, status} -> {:error, status}
    end
  end

  defp lookup("/lf.a2a.v1.A2AService/" <> method), do: JSONRPC.from_method(method)
  defp lookup(method), do: JSONRPC.from_method(method)
  defp error(name, reason), do: {:error, Status.error(:grpc, name, reason)}

  @doc "The HTTP/2 path for the selected RPC."
  @spec path(operation :: atom()) :: String.t()
  def path(operation), do: "/" <> Bindings.service() <> "/" <> JSONRPC.method(operation)

  @doc "Encodes the operation's request or response with the generated A2A types."
  @spec encode(operation :: atom(), direction :: direction(), fields :: map()) ::
          {:ok, binary()} | {:error, :encode | :unavailable}
  def encode(operation, direction, fields),
    do: pack(Bindings.operations()[operation][direction], fields)

  @doc "Decodes one protobuf message with the operation's generated request or response type."
  @spec decode(operation :: atom(), direction :: direction(), data :: binary()) ::
          {:ok, map()} | {:error, :decode | :unavailable}
  def decode(operation, direction, data) do
    with {:ok, fields} <- unpack(Bindings.operations()[operation][direction], data) do
      {:ok, defaults(operation, direction, fields)}
    end
  end

  # Proto3 omits implicit defaults on the wire even for required fields.
  defp defaults(:list_tasks, :output, fields),
    do:
      Map.merge(
        %{"tasks" => [], "nextPageToken" => "", "totalSize" => 0, "pageSize" => 0},
        fields
      )

  defp defaults(:list_task_push_notification_configs, :output, fields),
    do: Map.merge(%{"configs" => [], "nextPageToken" => ""}, fields)

  defp defaults(:get_extended_agent_card, :output, fields),
    do: Map.put_new(fields, "description", "")

  defp defaults(_, _, fields), do: fields

  @doc "Encodes a gRPC Status and packs its ErrorInfo detail as protobuf Any."
  @spec encode_status(status :: map()) :: {:ok, binary()} | {:error, :encode | :unavailable}
  def encode_status(status), do: pack_status(status)

  @doc "Extracts only recognized A2A ErrorInfo from binary status details."
  @spec reason(data :: binary()) :: String.t() | nil
  def reason(data), do: unpack_reason(data)

  @doc "Frames an uncompressed binary message for an HTTP/2 data stream."
  @spec frame(data :: binary()) :: binary()
  def frame(data), do: <<0, byte_size(data)::32, data::binary>>

  @doc "Extracts complete uncompressed messages, enforcing the limit even on partial frames."
  @spec feed(buffer :: binary(), chunk :: binary(), max_bytes :: pos_integer()) ::
          {:ok, binary(), [binary()]} | {:error, atom()}
  def feed(buffer, chunk, max_bytes), do: frames(buffer <> chunk, max_bytes, [])

  defp frames(<<0, size::32, _::binary>>, max, _) when size > max, do: {:error, :frame_limit}

  defp frames(<<0, size::32, msg::binary-size(size), rest::binary>>, max, acc),
    do: frames(rest, max, [msg | acc])

  defp frames(<<flag, _::binary>>, _, _) when flag != 0, do: {:error, :compression}
  defp frames(buffer, _, acc), do: {:ok, buffer, Enum.reverse(acc)}

  if Code.ensure_loaded?(Protobuf) do
    alias Lemieux.A2A.Proto
    @type_url "type.googleapis.com/google.rpc.ErrorInfo"

    defp pack(type, fields) do
      case Protobuf.JSON.from_decoded(fields, type, ignore_unknown_fields: true) do
        {:ok, message} -> {:ok, Protobuf.encode(message)}
        _ -> {:error, :encode}
      end
    rescue
      _ -> {:error, :encode}
    end

    defp unpack(type, data) do
      # to_encodable leaves enum values as atoms. Complete the ProtoJSON
      # conversion before validating alongside the two JSON bindings.
      case data |> Protobuf.decode(type) |> Protobuf.JSON.to_encodable() do
        {:ok, map} -> {:ok, map |> JSON.encode!() |> JSON.decode!()}
        _ -> {:error, :decode}
      end
    rescue
      _ -> {:error, :decode}
    end

    defp pack_status(%{"code" => code, "message" => message, "details" => [info]}) do
      with {:ok, bytes} <- pack(Proto.ErrorInfo, Map.delete(info, "@type")) do
        detail = struct!(Google.Protobuf.Any, type_url: @type_url, value: bytes)
        status = struct!(Proto.Status, code: code, message: message, details: [detail])
        {:ok, Protobuf.encode(status)}
      end
    end

    # Never resolve arbitrary peer-supplied Any type URLs to BEAM modules.
    defp unpack_reason(data) do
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
  else
    defp pack(_, _), do: {:error, :unavailable}
    defp unpack(_, _), do: {:error, :unavailable}
    defp pack_status(_), do: {:error, :unavailable}
    defp unpack_reason(_), do: nil
  end
end
