defmodule Lemieux.A2A.REST do
  @moduledoc """
  A2A 1.0 HTTP+JSON binding. Mount at the advertised base URL and pass the
  remaining request target, including the raw query, to `dispatch/5`. The
  host owns TLS, authentication, input limits, and socket cancellation.

  The result is `{status, headers, payload}`. Encode ordinary payloads as
  JSON. For `text/event-stream`, write `Lemieux.A2A.SSE.frame/1` around the
  initial payload and each subsequent `Lemieux.A2A.SSE.response/2`. Close
  the subscription with `Lemieux.A2A.Handler.close_stream/2` on disconnect.
  """

  alias Lemieux.A2A.{Bindings, Card, Handler, ProtoJSON, Server, Signature, Status}

  @media "application/a2a+json"
  @json %{"content-type" => @media}
  @stream %{"content-type" => "text/event-stream"}
  @invalid {:error, "InvalidParams", "invalid path, query or request body"}

  @doc """
  Handles a request with a caller identity in `:principal` and a mounted
  `:server`. Discovery at the origin's well-known path serves the public
  card with conditional GET support. The host can also call `discovery/2`.
  """
  @spec dispatch(
          verb :: String.t(),
          target :: String.t(),
          body :: binary() | nil,
          headers :: Enumerable.t(),
          opts :: keyword()
        ) :: {integer(), map(), map() | nil}
  def dispatch("GET", "/.well-known/agent-card.json", _body, headers, opts),
    do: discovery(headers, opts)

  def dispatch(verb, target, body, headers, opts) do
    with :ok <- authenticate(opts),
         :ok <- Handler.media_type(headers, [@media, "application/json"]),
         {:ok, operation, params, service} <- decode(verb, target, body),
         opts = Handler.service_options(Enum.to_list(headers) ++ service, opts),
         {:ok, result} <- Handler.request(operation, params, opts) do
      {200, content_headers(operation), result}
    else
      {:error, name, reason} -> error(name, reason)
    end
  end

  defp authenticate(opts) do
    if is_binary(opts[:principal]) and opts[:principal] != "",
      do: :ok,
      else: {:error, "Unauthenticated", "host authentication required"}
  end

  defp content_headers(:get_extended_agent_card),
    do: Map.put(@json, "cache-control", "private, no-store")

  defp content_headers(operation), do: if(Handler.stream?(operation), do: @stream, else: @json)

  defp error(name, reason) do
    status = Status.error(:http, name, reason)
    {status["code"], @json, %{"error" => status}}
  end

  @doc """
  The public card with a content-derived ETag. Set the cache lifetime with
  `:max_age`. An optional UTC `:last_modified` DateTime must reflect changes
  to the entire representation, including signatures.
  """
  @spec discovery(headers :: Enumerable.t(), opts :: keyword()) :: {integer(), map(), map() | nil}
  def discovery(headers, opts) do
    with {:ok, card} <- Server.card(opts),
         {:ok, json} <- Signature.publish(Card.to_json(card), opts) do
      hash = :crypto.hash(:sha256, JSON.encode!(json)) |> Base.url_encode64(padding: false)
      etag = ~s("#{hash}")
      cache = "public, max-age=#{Keyword.get(opts, :max_age, 300)}"
      fields = %{"content-type" => "application/json", "etag" => etag, "cache-control" => cache}
      fields = last_modified(fields, opts[:last_modified])

      if matches?(headers, etag, opts[:last_modified]),
        do: {304, fields, nil},
        else: {200, fields, json}
    else
      {:error, _} ->
        error("InternalError", "agent card unavailable")
    end
  end

  defp last_modified(fields, nil), do: fields

  defp last_modified(fields, %DateTime{} = modified),
    do: Map.put(fields, "last-modified", Req.Utils.format_http_date(modified))

  defp matches?(headers, etag, modified) do
    names =
      Enum.group_by(headers, fn {name, _} -> String.downcase(name, :ascii) end, &elem(&1, 1))

    case names["if-none-match"] do
      nil ->
        unchanged?(names["if-modified-since"], modified)

      values ->
        Enum.any?(values, fn value ->
          Enum.any?(String.split(value, ","), &(String.trim(&1) in [etag, "W/" <> etag, "*"]))
        end)
    end
  end

  defp unchanged?([date], %DateTime{} = modified) do
    case Req.Utils.parse_http_date(date) do
      {:ok, since} -> DateTime.compare(DateTime.truncate(modified, :second), since) != :gt
      _ -> false
    end
  end

  defp unchanged?(_, _), do: false

  @doc "Maps an operation to its HTTP verb, relative target and optional JSON body."
  @spec encode(operation :: atom(), params :: map()) ::
          {:ok, String.t(), String.t(), binary() | nil} | {:error, String.t()}
  def encode(operation, params) do
    spec = Bindings.operations()[operation]
    path = if params["tenant"], do: [{"tenant", ""} | spec.path], else: spec.path
    target = "/" <> Enum.map_join(path, "/", &segment(&1, params))
    remaining = Map.drop(params, ["tenant" | spec.fields])

    case spec.verb do
      "POST" ->
        {:ok, "POST", target, JSON.encode!(remaining)}

      verb ->
        query = URI.encode_query(remaining, :rfc3986)
        {:ok, verb, if(query == "", do: target, else: target <> "?" <> query), nil}
    end
  rescue
    _ in [ArgumentError, KeyError, Protocol.UndefinedError, FunctionClauseError] ->
      {:error, "invalid HTTP+JSON request parameters"}
  end

  defp segment({key, suffix}, params) do
    value = Map.fetch!(params, key)

    encoded =
      case value do
        "." -> "%2E"
        ".." -> "%2E%2E"
        _ -> URI.encode(value, &URI.char_unreserved?/1)
      end

    encoded <> suffix
  end

  defp segment(literal, _params), do: literal

  @doc "Decodes a request target and body without invoking the operation."
  @spec decode(verb :: String.t(), target :: String.t(), body :: binary() | nil) ::
          {:ok, atom(), map(), list()} | {:error, String.t(), String.t()}
  def decode(verb, "/" <> target, body) do
    [path | query] = String.split(target, "?", parts: 2)
    parts = String.split(path, "/")

    with true <- valid_escape?(target),
         {:ok, operation, ids} <- route(verb, parts),
         {:ok, filters, service} <- query(List.first(query, "")),
         {:ok, params} <- body(verb, body),
         {:ok, params} <- ProtoJSON.input(operation, params),
         {:ok, params} <- merge(verb, ids, filters, params) do
      {:ok, operation, params, service}
    else
      {:error, _, _} = error -> error
      _ -> @invalid
    end
  end

  def decode(_, _, _), do: @invalid

  # Resolve literal actions before generic resource IDs. Decode only captured
  # segments so an escaped slash or colon cannot select another operation.
  defp route(verb, [tenant | rest] = parts) do
    cond do
      found = match_route(verb, parts) ->
        found

      found = match_route(verb, rest) ->
        {:ok, op, ids} = found
        {:ok, op, Map.put(ids, "tenant", URI.decode(tenant))}

      true ->
        {:error, "MethodNotFound", "unknown HTTP+JSON route"}
    end
  end

  defp match_route(verb, parts) do
    Bindings.operations()
    |> Enum.sort_by(fn {_op, spec} -> action?(List.last(spec.path)) end, :desc)
    |> Enum.filter(fn {op, spec} ->
      verb == spec.verb or (op == :subscribe_to_task and verb == "POST")
    end)
    |> Enum.find_value(fn {op, spec} ->
      case capture(spec.path, parts, %{}) do
        nil -> nil
        fields -> {:ok, op, fields}
      end
    end)
  end

  defp action?({_key, suffix}), do: suffix != ""
  defp action?(_), do: false

  defp capture([], [], fields), do: fields
  defp capture([key | pattern], [key | path], fields), do: capture(pattern, path, fields)

  defp capture([{key, suffix} | pattern], [part | path], fields) do
    if String.ends_with?(part, suffix) do
      raw = binary_part(part, 0, byte_size(part) - byte_size(suffix))
      capture(pattern, path, Map.put(fields, key, URI.decode(raw)))
    end
  end

  defp capture(_, _, _), do: nil

  defp valid_escape?(target),
    do:
      String.valid?(target) and not Regex.match?(~r/%(?![0-9A-Fa-f]{2})/, target) and
        String.valid?(URI.decode(target))

  defp query(raw) do
    fields = URI.query_decoder(raw, :rfc3986) |> Enum.to_list()

    {service, filters} =
      Enum.split_with(fields, fn {key, _} ->
        String.downcase(key, :ascii) in ["a2a-version", "a2a-extensions"]
      end)

    converted = Map.new(filters, fn {key, value} -> {key, cast(key, value)} end)

    if length(filters) == map_size(converted),
      do: {:ok, converted, service},
      else: @invalid
  end

  defp cast(key, value) when key in ["pageSize", "historyLength"] do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> value
    end
  end

  defp cast("includeArtifacts", "true"), do: true
  defp cast("includeArtifacts", "false"), do: false
  defp cast(_key, value), do: value

  defp body(_, body) when body in ["", nil], do: {:ok, %{}}

  defp body("POST", raw) do
    case ProtoJSON.decode(raw) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> @invalid
    end
  end

  defp body(_, _), do: @invalid

  defp merge(verb, ids, filters, params) do
    source = if verb == "POST", do: params, else: filters
    conflicts = Enum.any?(ids, fn {key, value} -> Map.get(source, key, value) != value end)

    cond do
      conflicts -> @invalid
      verb == "POST" and map_size(filters) > 0 -> @invalid
      Map.has_key?(source, "tenant") and not Map.has_key?(ids, "tenant") -> @invalid
      true -> {:ok, Map.merge(source, ids)}
    end
  end
end
