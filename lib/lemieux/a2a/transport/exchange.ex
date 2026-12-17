defmodule Lemieux.A2A.Transport.Exchange do
  @moduledoc false
  alias Lemieux.A2A.{Card, Error, GRPC, Handler, JSONRPC, ProtoJSON, REST, Status}
  alias Lemieux.A2A.Transport.StreamResponse

  @reserved ~w(a2a-version a2a-extensions content-type accept te grpc-encoding grpc-accept-encoding)
  @tls_options ~w(cacerts cacertfile certfile keyfile)a
  @media %{
    jsonrpc: "application/json",
    http_json: "application/a2a+json",
    grpc: "application/grpc"
  }

  @spec valid_url?(url :: term()) :: boolean()
  def valid_url?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, uri} ->
        uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
          is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment)

      _ ->
        false
    end
  end

  def valid_url?(_), do: false

  @spec call(url :: String.t(), operation :: atom(), params :: map(), opts :: keyword()) ::
          tuple()
  def call(url, operation, params, opts),
    do: request(url, operation, params, opts, &result/3)

  @spec discovery(url :: String.t(), opts :: keyword()) :: tuple()
  def discovery(url, opts), do: request(url, :card, %{}, opts, &with_headers/3)

  defp request(url, operation, params, opts, finish) when is_map(params) do
    message = if is_map(params["message"]), do: params["message"], else: %{}
    binding = if operation == :card, do: :jsonrpc, else: Keyword.get(opts, :binding, :jsonrpc)

    request = %{
      id: Lemieux.ID.generate(),
      operation: operation,
      stream: Handler.stream?(operation),
      binding: binding,
      task_id: params["id"] || message["taskId"],
      context_id: message["contextId"]
    }

    with {:ok, params} <- Error.check(route(params, opts[:tenant]), opts, :invalid_request),
         :ok <- Error.check(validate(url, request, params, opts), opts, :invalid_request),
         {:ok, http} <- Error.check(encode(url, request, params), opts, :invalid_request),
         {:ok, response} <- execute(http, request, opts) do
      finish.(response, request, opts)
    end
  end

  defp request(_, _, _, opts, _), do: Error.fail(opts, :invalid_request, "invalid parameters")

  defp result(response, request, opts) do
    with :ok <- success(response, request, opts),
         do: Error.check(decode(response, request, opts), opts)
  end

  defp with_headers(%{status: 304, headers: headers}, _, _), do: {:ok, :unchanged, headers}

  defp with_headers(%{status: status}, _, opts) when status in 201..299,
    do: Error.fail(opts, :invalid_response, "unexpected discovery status")

  defp with_headers(response, request, opts) do
    with {:ok, card} <- result(response, request, opts),
         do: {:ok, card, response.headers}
  end

  # Caller-supplied filters and configs must not change the selected interface.
  defp route(%{"tenant" => other}, tenant) when other != tenant,
    do: {:error, "tenant does not match the selected interface"}

  defp route(params, nil), do: {:ok, Map.delete(params, "tenant")}
  defp route(params, tenant), do: {:ok, Map.put(params, "tenant", tenant)}

  defp tls?(url, opts) do
    case Keyword.fetch(opts, :tls) do
      :error ->
        true

      {:ok, tls} ->
        URI.parse(url).scheme == "https" and not Keyword.has_key?(opts, :finch) and
          Keyword.keyword?(tls) and Keyword.drop(tls, @tls_options) == []
    end
  end

  defp validate(url, request, params, opts) do
    cond do
      not valid_url?(url) ->
        {:error, "invalid agent endpoint"}

      not tls?(url, opts) ->
        {:error, "TLS options require HTTPS and a supported trust or client certificate setting"}

      not Map.has_key?(@media, request.binding) ->
        {:error, "unsupported protocol binding"}

      not Card.compatible?(Keyword.get(opts, :version, "1.0")) ->
        {:error, "unsupported A2A version"}

      not Card.extension_uris?(Keyword.get(opts, :extensions, [])) ->
        {:error, "invalid A2A extensions"}

      not permitted?(request, opts) ->
        {:error, "operation unavailable on selected interface"}

      true ->
        JSONRPC.validate_params(request.operation, params)
    end
  end

  @push_ops ~w(create_task_push_notification_config get_task_push_notification_config
                delete_task_push_notification_config list_task_push_notification_configs)a

  defp permitted?(request, opts) do
    caps = opts[:capabilities]
    push = request.operation in @push_ops or not is_nil(opts[:push_config])

    is_nil(caps) or
      ((not request.stream or caps[:streaming] == true) and
         (request.operation != :get_extended_agent_card or caps[:extended_agent_card] == true) and
         (not push or caps[:push_notifications] == true))
  end

  defp encode(url, %{operation: :card}, _) do
    uri = URI.parse(url)
    {:ok, [method: :get, url: URI.to_string(%{uri | path: "/.well-known/agent-card.json"})]}
  end

  defp encode(url, %{binding: :jsonrpc, operation: op, id: id}, params),
    do: {:ok, [method: :post, url: url, body: JSONRPC.encode(JSONRPC.request(op, params, id))]}

  defp encode(url, %{binding: :http_json, operation: op}, params) do
    with {:ok, verb, target, body} <- REST.encode(op, params) do
      method = %{"GET" => :get, "POST" => :post, "DELETE" => :delete}[verb]
      {:ok, [method: method, url: String.trim_trailing(url, "/") <> target, body: body]}
    end
  end

  defp encode(url, %{binding: :grpc, operation: op}, params) do
    case GRPC.encode(op, :input, params) do
      {:ok, encoded} ->
        {:ok,
         [
           method: :post,
           url: String.trim_trailing(url, "/") <> GRPC.path(op),
           body: GRPC.frame(encoded)
         ]}

      {:error, :unavailable} ->
        {:error, "gRPC requires the optional protobuf dependency"}

      _ ->
        {:error, "could not encode gRPC request"}
    end
  end

  defp execute(http, request, opts) do
    timeout = Keyword.get(opts, :timeout, 180_000)
    max = Keyword.get(opts, :max_response_bytes, 2_000_000)

    into = fn {:data, chunk}, {req, resp} ->
      collect(chunk, req, resp, request, opts, max)
    end

    options =
      http ++
        [
          headers: headers(request, opts),
          receive_timeout: timeout,
          retry: false,
          redirect: false,
          compressed: false,
          decode_body: false,
          into: into
        ] ++ Keyword.take(opts, [:auth]) ++ connection(request.binding, opts)

    case bounded_request(options, timeout) do
      {:ok, _} = ok -> ok
      {:error, :deadline} -> Error.fail(opts, :deadline, "agent request timed out")
      {:error, %{reason: :timeout}} -> Error.fail(opts, :deadline, "agent request timed out")
      _ -> Error.fail(opts, :transport, "could not reach agent endpoint")
    end
  end

  defp connection(binding, opts) do
    protocols = if binding == :grpc, do: [protocols: [:http2]], else: []

    cond do
      opts[:finch] ->
        [finch: opts[:finch]]

      opts[:tls] ->
        [
          connect_options:
            Keyword.put(protocols, :transport_opts, [verify: :verify_peer] ++ opts[:tls])
        ]

      binding == :grpc ->
        [connect_options: protocols]

      true ->
        []
    end
  end

  defp headers(request, opts) do
    media = @media[request.binding]
    accept = if request.stream and request.binding != :grpc, do: "text/event-stream", else: media

    user =
      Enum.reject(Keyword.get(opts, :headers, []), fn {key, _} ->
        String.downcase(to_string(key), :ascii) in @reserved
      end)

    base = [{"accept", accept}, {"a2a-version", "1.0"}, {"content-type", media} | user]
    base = if request.binding == :grpc, do: [{"te", "trailers"} | base], else: base

    case Keyword.get(opts, :extensions, []) do
      [] -> base
      uris -> [{"a2a-extensions", Enum.join(uris, ",")} | base]
    end
  end

  defp bounded_request(options, timeout) do
    task = Task.async(fn -> send_request(options) end)

    case Task.yield(task, timeout) do
      {:ok, result} ->
        result

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :deadline}
    end
  end

  # Malformed credentials and HTTP adapter failures may include the full URL
  # or authorization header in exception text. Keep them inside the boundary.
  defp send_request(options) do
    Req.request(options)
  rescue
    _ -> {:error, :request_failed}
  end

  defp collect(chunk, req, resp, request, opts, max) do
    if request.stream and resp.status in 200..299 and streaming?(resp, request) do
      state = if is_map(resp.body), do: resp.body, else: %{buffer: "", bytes: 0, task: nil}

      with true <- state.bytes + byte_size(chunk) <= max,
           {:ok, updated} <- StreamResponse.consume(state, chunk, request, opts) do
        {:cont, {req, %{resp | body: updated}}}
      else
        {:error, %Error{}} = error -> {:halt, {req, %{resp | body: error}}}
        _ -> {:halt, {req, %{resp | body: {:error, :invalid_stream}}}}
      end
    else
      bytes = (resp.body || "") <> chunk

      if byte_size(bytes) > max,
        do: {:halt, {req, %{resp | body: {:error, :response_limit}}}},
        else: {:cont, {req, %{resp | body: bytes}}}
    end
  end

  defp streaming?(_, %{binding: :grpc}), do: true

  defp streaming?(resp, _),
    do:
      Enum.any?(
        Req.Response.get_header(resp, "content-type"),
        &String.starts_with?(&1, "text/event-stream")
      )

  defp success(%{status: status} = resp, request, opts) when status not in 200..299 do
    reason = if request.binding == :http_json, do: http_reason(resp.body)

    Error.fail(opts, :http, "agent answered HTTP #{status}#{suffix(reason)}",
      status: status,
      reason: reason
    )
  end

  defp success(%{body: {:error, %Error{}} = error}, _, _), do: error

  defp success(%{body: {:error, reason}}, _, opts),
    do: Error.fail(opts, :invalid_response, "response rejected: #{reason}")

  defp success(resp, %{binding: :grpc}, opts) do
    fields = Map.merge(resp.headers, resp.trailers)

    case fields["grpc-status"] do
      ["0"] -> :ok
      [status] -> grpc_error(status, fields, opts)
      _ -> Error.fail(opts, :invalid_response, "missing gRPC status")
    end
  end

  defp success(_, _, _), do: :ok

  defp grpc_error(status, fields, opts) do
    reason =
      case fields["grpc-status-details-bin"] do
        [value] -> decode_details(value)
        _ -> nil
      end

    case Integer.parse(status) do
      {n, ""} when n in 1..16 ->
        Error.fail(opts, :grpc, "gRPC status #{n}#{suffix(reason)}", status: n, reason: reason)

      _ ->
        Error.fail(opts, :invalid_response, "invalid gRPC status")
    end
  end

  defp decode_details(value) do
    case Base.decode64(value, padding: false) do
      {:ok, data} -> GRPC.reason(data)
      _ -> nil
    end
  end

  defp http_reason(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, %{"error" => %{"details" => details}}} -> Status.reason(details)
      _ -> nil
    end
  end

  defp http_reason(_), do: nil
  defp suffix(nil), do: ""
  defp suffix(reason), do: " (#{reason})"

  defp decode(%{body: %{buffer: "", task: task}}, %{stream: true}, opts) do
    if StreamResponse.finished?(task), do: {:ok, task}, else: incomplete(opts)
  end

  defp decode(%{body: body}, %{stream: true, binding: :jsonrpc} = request, opts)
       when is_binary(body) do
    # Failures before opening SSE arrive as an ordinary JSON-RPC response.
    case JSONRPC.decode(body) do
      {:ok, %{"error" => _} = envelope} -> StreamResponse.unwrap(envelope, request, opts)
      _ -> incomplete(opts)
    end
  end

  defp decode(_, %{stream: true}, opts), do: incomplete(opts)

  defp decode(%{body: body}, %{binding: :grpc} = request, opts) do
    case GRPC.feed("", body || "", Keyword.get(opts, :max_response_bytes, 2_000_000)) do
      {:ok, "", [data]} -> protobuf_result(GRPC.decode(request.operation, :output, data))
      _ -> {:error, "invalid unary gRPC response"}
    end
  end

  defp decode(%{status: 204}, %{operation: :delete_task_push_notification_config}, _),
    do: {:ok, %{}}

  defp decode(%{body: body}, request, opts) do
    case ProtoJSON.decode(body || "") do
      {:ok, json} when request.operation == :card -> {:ok, json}
      {:ok, json} -> StreamResponse.unwrap(json, request, opts)
      _ -> {:error, "agent sent invalid JSON"}
    end
  end

  defp protobuf_result({:error, _}), do: {:error, "invalid protobuf response"}
  defp protobuf_result(result), do: result

  defp incomplete(opts),
    do:
      Error.fail(
        opts,
        :incomplete_response,
        "stream ended before a final or interrupted task status; retrieve or subscribe to the task"
      )
end
