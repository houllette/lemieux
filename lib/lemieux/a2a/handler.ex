defmodule Lemieux.A2A.Handler do
  @moduledoc """
  Host adapter for authenticated A2A 1.0 JSON-RPC. Use `http/3` with the
  actual request headers, `principal: stable_identity` and `server: pid_or_name`.
  The host owns body limits, TLS, authentication, authorization, socket writes
  and admission across server instances.

  The lower-level `dispatch/2` handles unary operations. `open_stream/2`
  returns an initial envelope. Enumerate its result with `responses/2` to
  frame all stream updates in order. Halting enumeration removes the
  subscription. If a client disconnects before starting enumeration,
  `close_stream/2` removes it explicitly.
  """
  alias Lemieux.A2A.{Bindings, Card, JSONRPC, Server, Signature, SSE, Task}

  @json %{"content-type" => "application/json"}

  @doc """
  Serves one JSON-RPC HTTP POST. Returns the status, response headers and
  JSON envelope. For an SSE response, enumerate `responses/2` on the result
  and wrap each item with `JSONRPC.reply/2` using the original ID. The host
  must authenticate the caller and enforce a body size limit before dispatch.
  """
  @spec http(body :: binary(), headers :: Enumerable.t(), opts :: keyword()) ::
          {integer(), map(), map()}
  def http(body, headers, opts) do
    with :ok <- authorized(opts),
         :ok <- media_type(headers, ["application/json"]),
         {:ok, envelope} <- JSONRPC.decode(body) do
      opts = service_options(headers, opts)

      {reply, metadata} =
        JSONRPC.perform_with_metadata(envelope, &request_with_metadata(&1, &2, opts))

      {200, Map.merge(http_headers(envelope["method"], reply), metadata), reply}
    else
      {:error, "InvalidRequest", reason} ->
        {401, @json, JSONRPC.error(nil, "InvalidRequest", reason)}

      {:error, name, reason} ->
        {200, @json, JSONRPC.error(nil, name, reason)}

      {:error, envelope} ->
        {200, @json, envelope}
    end
  end

  defp http_headers("GetExtendedAgentCard", _),
    do: Map.put(@json, "cache-control", "private, no-store")

  defp http_headers(method, %{"result" => _})
       when method in ["SendStreamingMessage", "SubscribeToTask"],
       do: %{"content-type" => "text/event-stream"}

  defp http_headers(_, _), do: @json

  @doc false
  @spec media_type(headers :: Enumerable.t(), accepted :: [String.t()]) :: :ok | tuple()
  def media_type(headers, accepted) do
    values =
      for {name, value} <- headers,
          String.downcase(name, :ascii) == "content-type",
          do:
            value
            |> String.split(";", parts: 2)
            |> hd()
            |> String.trim()
            |> String.downcase(:ascii)

    if values == [] or (length(values) == 1 and hd(values) in accepted),
      do: :ok,
      else: {:error, "ContentTypeNotSupported", "unsupported request media type"}
  end

  @doc """
  Answers one unary JSON-RPC request body with the response envelope to encode.

  Requires `:principal`, the authenticated caller's stable identity. `:server`
  names the server to call (`Lemieux.A2A.Server` by default), and a
  missing or incompatible `:version` is refused. Streaming methods are refused here
  and go through `open_stream/2`.
  """
  @spec dispatch(body :: binary(), opts :: keyword()) :: map()
  def dispatch(body, opts) do
    JSONRPC.dispatch(body, fn operation, params ->
      if stream?(operation),
        do: {:error, "UnsupportedOperation", "use open_stream for SSE"},
        else: request(operation, params, opts)
    end)
  end

  @doc """
  Starts `SendStreamingMessage` or `SubscribeToTask` for the calling process and
  returns the envelope to write as the stream's first frame.

  Takes the options `dispatch/2` takes. For an envelope with a result, pass
  that result to `responses/2` on this process and frame each response with
  the original request ID as described by `http/3`.
  """
  @spec open_stream(body :: binary(), opts :: keyword()) :: map()
  def open_stream(body, opts) do
    JSONRPC.dispatch(body, fn operation, params ->
      if stream?(operation),
        do: request(operation, params, opts),
        else: {:error, "UnsupportedOperation", "use a streaming method"}
    end)
  end

  @doc """
  Resolves the A2A service parameters in a header or metadata collection.
  Use the headers of the current request. An absent version means 0.3.
  """
  @spec service_options(headers :: Enumerable.t(), opts :: keyword()) :: keyword()
  def service_options(headers, opts \\ []) do
    fields = Enum.group_by(headers, fn {key, _} -> String.downcase(key, :ascii) end, &elem(&1, 1))

    version =
      case fields["a2a-version"] do
        [value] -> value
        _ -> nil
      end

    extensions = extension_uris(Map.get(fields, "a2a-extensions", []))
    Keyword.merge(opts, version: version, extensions: extensions)
  end

  @doc false
  @spec extension_uris(values :: [String.t()]) :: [String.t()]
  def extension_uris(values) do
    for value <- values,
        uri <- String.split(value, ","),
        trimmed = String.trim(uri),
        trimmed != "",
        uniq: true,
        do: trimmed
  end

  @doc """
  Authenticated ProtoJSON entry point for all bindings. A streaming operation
  returns its first response and subscribes the caller to subsequent events.
  """
  @spec request(operation :: atom(), params :: map(), opts :: keyword()) :: tuple()
  def request(operation, params, opts) do
    with {:ok, result, _metadata} <- request_with_metadata(operation, params, opts),
         do: {:ok, result}
  end

  @doc false
  @spec request_with_metadata(operation :: atom(), params :: map(), opts :: keyword()) :: tuple()
  def request_with_metadata(operation, params, opts) do
    with :ok <- authorized(opts),
         :ok <- version(opts),
         :ok <- supported(operation),
         :ok <- JSONRPC.validate_params(operation, params) do
      if stream?(operation),
        do: streaming(operation, params, opts),
        else: perform(operation, params, opts)
    else
      {:error, reason} -> {:error, "InvalidParams", reason}
      error -> error
    end
  end

  @doc "Whether this operation produces a stream of responses."
  @spec stream?(operation :: atom()) :: boolean()
  def stream?(operation), do: match?(%{stream: true}, Bindings.operations()[operation])

  defp supported(operation) do
    if Keyword.has_key?(Bindings.operations(), operation),
      do: :ok,
      else: {:error, "MethodNotFound", "unknown operation"}
  end

  defp streaming(:send_streaming_message, params, opts) do
    params =
      Map.update(
        params,
        "configuration",
        %{"returnImmediately" => true},
        &Map.put(&1, "returnImmediately", true)
      )

    result = perform(:send_message, params, Keyword.put(opts, :stream, self()))
    maybe_end_interrupted_stream(result)
    result
  end

  defp streaming(:subscribe_to_task, params, opts) do
    if is_binary(params["id"]), do: flush_end_stream(params["id"])

    # The operation already returns the initial snapshot. Repeating its
    # status would close a fresh subscription to an interrupted task.
    perform(:subscribe_to_task, params, Keyword.merge(opts, stream: self(), snapshot: true))
  end

  defp maybe_end_interrupted_stream({:ok, %{"task" => %{"id" => id} = json}, _metadata}) do
    case Task.from_json(json) do
      {:ok, task} ->
        if Task.interrupted?(task), do: send(self(), {:a2a, id, :end_stream})

      _invalid ->
        :ok
    end
  end

  defp maybe_end_interrupted_stream(_result), do: :ok

  @doc """
  Enumerates a raw StreamResponse and its subsequent updates on the process
  that opened the stream. Use one process per connection. A direct message
  ends immediately. A subscription opened while waiting for input stays
  open for the answer. Terminal or newly interrupted states end the stream, as
  does halting enumeration on a client disconnect. An idle timeout
  (`:stream_timeout`, default 190 s) ends an incomplete stream without
  inventing a final state.
  """
  @spec responses(first :: map(), opts :: keyword()) :: Enumerable.t()
  def responses(%{"message" => _} = first, _opts), do: [first]

  def responses(%{"task" => json} = first, opts) do
    {:ok, task} = Task.from_json(json)
    timeout = Keyword.get(opts, :stream_timeout, 190_000)

    Stream.resource(
      fn -> :first end,
      fn
        :first -> {[first], start_stream(task)}
        :closed -> {:halt, :closed}
        stage -> next_event(task, timeout, stage)
      end,
      fn _ -> close_stream(task.id, opts) end
    )
  end

  defp start_stream(task) do
    cond do
      Task.terminal?(task) -> :closed
      Enum.any?(Task.artifacts(task), &(&1["artifactId"] == task.id <> ":0")) -> :append
      true -> :new
    end
  end

  defp next_event(%Task{id: id} = task, timeout, stage) do
    receive do
      {:a2a, ^id, :end_stream} ->
        {:halt, :closed}

      {:a2a, ^id, {:status, updated} = event} ->
        status = SSE.response(task, event)
        close = not Task.active?(updated)
        {finish_artifact(task, stage, close) ++ [status], if(close, do: :closed, else: stage)}

      {:a2a, ^id, {:delta, text}} ->
        {[SSE.response(task, {:delta, text, stage == :append, false})], :append}

      {:a2a, ^id, event} ->
        {[SSE.response(task, event)], stage}
    after
      timeout -> {:halt, :closed}
    end
  end

  # A provider can pause indefinitely before the next token. Emit every
  # delta immediately, then mark the artifact complete with an empty append.
  defp finish_artifact(task, :append, true), do: [SSE.response(task, {:delta, "", true, true})]
  defp finish_artifact(_, _, _), do: []

  @doc """
  Removes the calling process's subscription to task `id`, for when the HTTP
  client disconnects. Takes the options `dispatch/2` takes.
  """
  @spec close_stream(id :: String.t(), opts :: keyword()) :: tuple()
  def close_stream(id, opts) do
    flush_end_stream(id)
    Server.request(:unsubscribe, %{"id" => id}, Keyword.put(opts, :stream, self()))
  end

  defp flush_end_stream(id) do
    receive do
      {:a2a, ^id, :end_stream} -> flush_end_stream(id)
    after
      0 -> :ok
    end
  end

  defp perform(operation, params, opts) do
    with {:ok, result, active} <- Server.request_with_extensions(operation, params, opts),
         {:ok, payload} <- payload(operation, result, opts) do
      {:ok, payload, metadata(active)}
    end
  end

  defp metadata([]), do: %{}
  defp metadata(active), do: %{"a2a-extensions" => Enum.join(active, ", ")}

  defp payload(operation, %Task{} = task, _)
       when operation in [:send_message, :subscribe_to_task],
       do: {:ok, %{"task" => Task.to_json(task)}}

  defp payload(_, %Task{} = task, _), do: {:ok, Task.to_json(task)}

  defp payload(:send_message, %{"messageId" => _} = message, _),
    do: {:ok, %{"message" => message}}

  defp payload(_, %Card{} = card, opts) do
    case Signature.publish(Card.to_json(card), opts) do
      {:ok, signed} -> {:ok, signed}
      {:error, _} -> {:error, "InternalError", "agent card unavailable"}
    end
  end

  defp payload(_, result, _), do: {:ok, result}

  defp authorized(opts) do
    if is_binary(opts[:principal]) and opts[:principal] != "",
      do: :ok,
      else: {:error, "InvalidRequest", "host authentication required"}
  end

  defp version(opts) do
    if Card.compatible?(opts[:version]),
      do: :ok,
      else: {:error, "VersionNotSupported", "this agent supports A2A 1.0"}
  end
end
