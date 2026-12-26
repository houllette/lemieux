defmodule Lemieux.A2A.GRPC do
  @moduledoc """
  A2A service binding for a host's gRPC listener. Mount the methods under
  `lf.a2a.v1.A2AService`. Pass a decoded ProtoJSON map to `dispatch/4` or
  a single unframed protobuf message to `handle/4`. The host supplies the
  authenticated principal, tenant's server, metadata, size limits and TLS.

  Pass `:return_metadata` as `true` to either entry point for
  `{:ok, response, metadata}`. Send the map as initial gRPC metadata before
  writing the first message. It confirms any activated A2A extensions.
  Without this option successes remain `{:ok, response}`.

  For a successful stream, enumerate `Lemieux.A2A.Handler.responses/2`
  on the first decoded response. Encode each item with `encode/3` and
  direction `:output`. Halt enumeration on disconnect. For an error,
  set the gRPC status code and use `encode_status/1` for the binary
  `grpc-status-details-bin` trailer. Binary operations require the optional
  `:protobuf` dependency. No listener is started by Lemieux.
  """
  alias Lemieux.A2A.{Bindings, Handler, JSONRPC, ProtoCodec, ProtoJSON, Status}

  @type direction :: :input | :output
  @type result :: {:ok, map()} | {:ok, map(), map()} | {:error, map()}

  @doc "Runs a ProtoJSON request and returns the first response or a google.rpc.Status map."
  @spec dispatch(
          method :: String.t(),
          params :: map(),
          metadata :: Enumerable.t(),
          opts :: keyword()
        ) :: result()
  def dispatch(method, params, metadata, opts) do
    with {:ok, operation} <- lookup(method),
         {:ok, result, fields} <- request(operation, params, metadata, opts) do
      success(result, fields, opts)
    else
      :error -> error("MethodNotFound", "unknown gRPC method")
      {:error, status} -> {:error, status}
    end
  end

  @doc "Runs a binary request and returns a binary response or a google.rpc.Status map."
  @spec handle(
          method :: String.t(),
          payload :: binary(),
          metadata :: Enumerable.t(),
          opts :: keyword()
        ) ::
          {:ok, binary()} | {:ok, binary(), map()} | {:error, map()}
  def handle(method, payload, metadata, opts) do
    with {:ok, operation} <- lookup(method),
         {:ok, params} <- decode(operation, :input, payload),
         {:ok, result, fields} <- request(operation, params, metadata, opts),
         {:ok, bytes} <- encode(operation, :output, result) do
      success(bytes, fields, opts)
    else
      :error -> error("MethodNotFound", "unknown gRPC method")
      {:error, :unavailable} -> error("UnsupportedOperation", "protobuf unavailable")
      {:error, :decode} -> error("InvalidParams", "invalid request message")
      {:error, :encode} -> error("InvalidAgentResponse", "invalid response message")
      {:error, status} -> {:error, status}
    end
  end

  defp request(operation, params, metadata, opts) do
    with true <- is_binary(opts[:principal]) and opts[:principal] != "",
         service = Handler.service_options(metadata, opts),
         {:ok, _, _} = reply <- Handler.request_with_metadata(operation, params, service) do
      reply
    else
      false -> error("Unauthenticated", "host authentication required")
      {:error, name, reason} -> error(name, reason)
    end
  end

  defp success(result, fields, opts) do
    if opts[:return_metadata], do: {:ok, result, fields}, else: {:ok, result}
  end

  defp lookup("/lf.a2a.v1.A2AService/" <> method), do: JSONRPC.from_method(method)
  defp lookup(method), do: JSONRPC.from_method(method)
  defp error(name, reason), do: {:error, Status.error(:grpc, name, reason)}

  @doc "Whether this installation includes the optional binary codec."
  @spec available?() :: boolean()
  def available?, do: Code.ensure_loaded?(ProtoCodec)

  @doc "The HTTP/2 path for the selected RPC."
  @spec path(operation :: atom()) :: String.t()
  def path(operation), do: "/" <> Bindings.service() <> "/" <> JSONRPC.method(operation)

  @doc "Encodes the operation's request or response with the generated A2A types."
  @spec encode(operation :: atom(), direction :: direction(), fields :: map()) ::
          {:ok, binary()} | {:error, :encode | :unavailable}
  def encode(operation, direction, fields),
    do: codec(:pack, [Bindings.operations()[operation][direction], fields])

  @doc "Decodes one protobuf message with the operation's generated request or response type."
  @spec decode(operation :: atom(), direction :: direction(), data :: binary()) ::
          {:ok, map()} | {:error, :decode | :unavailable}
  def decode(operation, direction, data) do
    with {:ok, fields} <- codec(:unpack, [Bindings.operations()[operation][direction], data]) do
      defaults(operation, direction, fields)
    end
  end

  # Proto3 omits implicit defaults on the wire even for required fields.
  defp defaults(:list_tasks, :output, fields),
    do:
      {:ok,
       Map.merge(
         %{"tasks" => [], "nextPageToken" => "", "totalSize" => 0, "pageSize" => 0},
         fields
       )}

  defp defaults(:list_task_push_notification_configs, :output, fields),
    do: {:ok, Map.merge(%{"configs" => [], "nextPageToken" => ""}, fields)}

  defp defaults(:get_extended_agent_card, :output, fields) do
    case ProtoJSON.card(fields, :restore) do
      {:ok, _} = result -> result
      {:error, _} -> {:error, :decode}
    end
  end

  defp defaults(_, _, fields), do: {:ok, fields}

  @doc "Encodes a gRPC Status and packs its ErrorInfo detail as protobuf Any."
  @spec encode_status(status :: map()) :: {:ok, binary()} | {:error, :encode | :unavailable}
  def encode_status(status), do: codec(:pack_status, [status])

  @doc "Extracts only recognized A2A ErrorInfo from binary status details."
  @spec reason(data :: binary()) :: String.t() | nil
  def reason(data), do: if(available?(), do: codec(:unpack_reason, [data]))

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

  # Optional embedders compile the same HTTP client without the generated
  # modules. Calling the codec is the only operation that requires protobuf.
  defp codec(function, args) do
    if available?(), do: apply(ProtoCodec, function, args), else: {:error, :unavailable}
  end
end
