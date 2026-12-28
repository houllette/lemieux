defmodule Lemieux.Extensions.SystemOne.Client do
  @moduledoc """
  One explicit ReqLLM evaluation route. Build it with
  `new/1`. A host can supply a Req adapter
  for offline tests. Credentials and headers are excluded from inspection.

  ReqLLM's TypeSafe provider requires a bearer key. Its Ollama evaluation
  provider uses the same System One protocol and accepts keyless local
  servers. Use the latter contract for a host-declared endpoint, passing
  only the host's explicit headers. Accidentally inheriting a TypeSafe
  environment credential here would send it to an unrelated server.
  """
  @default_model "jev-1.13.0"
  @provider_types [:typesafe, :endpoint]
  @enforce_keys [:provider, :base_url, :default_model]
  @derive {Inspect, only: [:provider, :default_model]}
  defstruct [:provider, :base_url, :default_model, :api_key, :adapter, headers: %{}]

  @type t :: %__MODULE__{
          provider: :typesafe | :endpoint,
          base_url: String.t(),
          default_model: String.t(),
          api_key: String.t() | nil,
          headers: map(),
          adapter: function() | nil
        }

  @doc """
  Build an explicit route from a System One provider map. Pass a name, a
  type (:endpoint or :typesafe), a base URL, and a model for local servers.
  Unavailable destinations return nil. No network access or key lookup.
  """
  @spec new(provider :: map() | nil) :: t() | nil
  def new(provider) do
    validate_provider!(provider)

    case usable(provider) do
      {:ok, provider} ->
        {api_key, headers} = credential(provider)

        # A host can explicitly replace bearer authentication even for a
        # Jev model. Use the keyless protocol with the exact named header
        # in that case. The bearer route could look up a second key.
        %__MODULE__{
          provider: if(provider[:api_key_header], do: :endpoint, else: provider.type),
          api_key: api_key,
          base_url: String.trim(provider.base_url),
          default_model: provider.model,
          headers: headers
        }

      :unavailable ->
        nil
    end
  end

  @doc """
  Evaluate the named questions once, with a total deadline in milliseconds.
  A caller still checks the expected model, usage and application-specific
  invariants before acting. Keep errors private as they can contain input.
  """
  @spec evaluate(client :: t(), state :: map(), questions :: map(), timeout :: pos_integer()) ::
          {:ok, ReqLLM.Response.t()} | {:error, term()}
  def evaluate(client, state, questions, timeout) do
    bounded(timeout, fn -> evaluate_request(client, state, questions, timeout) end)
  end

  # ReqLLM 1.32 enforces a finite total_timeout in an unlinked task. If the
  # session cancels a hook, that task can continue sending after its caller
  # has gone. Keep Req inline inside one linked task with our total deadline.
  @doc false
  @spec bounded(timeout :: pos_integer(), call :: (-> term())) :: term()
  def bounded(timeout, call) do
    task =
      Task.async(fn ->
        try do
          call.()
        rescue
          # A host adapter exception may include credentials or excerpts.
          _ -> {:error, :provider_exception}
        catch
          _, _ -> {:error, :provider_exit}
        end
      end)

    case Task.yield(task, timeout) do
      {:ok, result} ->
        result

      _ ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  defp evaluate_request(client, state, questions, timeout) do
    {provider, headers, auth} = route(client)
    http = [redirect: false, retry: false, headers: Map.to_list(headers)]
    http = if client.adapter, do: Keyword.put(http, :adapter, client.adapter), else: http

    opts = [
      base_url: client.base_url,
      evaluate_path: "/v1/systemone",
      receive_timeout: timeout,
      total_timeout: :infinity,
      max_retries: 0,
      answer_validation: :strict,
      req_http_options: http
    ]

    ReqLLM.evaluate(model(provider, client.default_model), state, questions, auth ++ opts)
  end

  defp route(%{provider: :typesafe, api_key: key, headers: headers})
       when is_binary(key) and key != "",
       do: {:typesafe, headers, [api_key: key]}

  defp route(%{provider: :endpoint, api_key: nil, headers: headers}), do: {:ollama, headers, []}

  defp route(%{provider: :endpoint, api_key: key, headers: headers}) when is_binary(key),
    do: {:ollama, Map.put(headers, "authorization", "Bearer " <> key), []}

  # Deployed model IDs and local aliases need not be in the catalog.
  # Keep the wire ID literal and the capability limited to evaluation.
  defp model(provider, id) do
    %{
      provider: provider,
      id: id,
      capabilities: %{evaluate: true},
      execution: %{
        evaluate: %{
          supported: true,
          path: "/v1/systemone",
          family: "typesafe_systemone",
          wire_protocol: "typesafe_systemone",
          provider_model_id: id
        }
      }
    }
  end

  # Req combines headers case-insensitively. Map.put alone can send both
  # the configured key and a stale value with different capitalization.
  # A custom key header replaces bearer authentication entirely.
  defp credential(%{api_key: key} = provider) when is_binary(key) do
    header = provider[:api_key_header]
    reserved = ["authorization", header && String.downcase(header)]

    headers =
      Map.reject(Map.get(provider, :headers, %{}), fn {name, _} ->
        String.downcase(to_string(name)) in reserved
      end)

    if header, do: {nil, Map.put(headers, header, key)}, else: {key, headers}
  end

  defp credential(provider), do: {nil, Map.get(provider, :headers, %{})}

  # A provider is usable when a request to it could be built: a valid base
  # URL, a model to name, and for TypeSafe a key. `type: :endpoint` may have
  # no key at all — a scorer on a machine the person controls often has none.
  defp usable(%{type: :typesafe, api_key: key} = provider) do
    if present?(key),
      do:
        usable(Map.put(provider, :model, Map.get(provider, :model) || @default_model), :typesafe),
      else: :unavailable
  end

  # A gateway authenticates its callers: Ixway without its key is unusable,
  # not a keyless endpoint.
  defp usable(%{type: :endpoint, name: "ixway"} = provider),
    do: if(present?(provider[:api_key]), do: usable(provider, :endpoint), else: :unavailable)

  defp usable(%{type: :endpoint} = provider), do: usable(provider, :endpoint)
  defp usable(_provider), do: :unavailable

  defp usable(%{base_url: url} = provider, type) do
    model = Map.get(provider, :model)

    if present?(model) and valid_base_url?(url),
      do:
        {:ok,
         Map.merge(provider, %{
           type: type,
           model: String.trim(model),
           api_key: trimmed_key(provider)
         })},
      else: :unavailable
  end

  defp key_or_absent?(nil), do: true
  defp key_or_absent?(key) when is_binary(key), do: true
  defp key_or_absent?(_key), do: false

  defp trimmed_key(%{api_key: key}) when is_binary(key) do
    case String.trim(key) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed_key(_provider), do: nil

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  # Allow a prefix before /v1/systemone for per-account endpoints.
  # Credentials, a query or a fragment in the URL are refused: they would be
  # sent on the wire or silently dropped.
  @doc false
  @spec valid_base_url?(url :: term()) :: boolean()
  def valid_base_url?(url) when is_binary(url) do
    case URI.new(String.trim(url)) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  def valid_base_url?(_url), do: false

  @doc false
  @spec validate_provider!(provider :: term()) :: :ok
  def validate_provider!(nil), do: :ok

  def validate_provider!(%{name: name, type: type, base_url: url} = provider)
      when is_binary(name) and type in @provider_types and is_binary(url) do
    unless key_or_absent?(Map.get(provider, :api_key)),
      do: raise(ArgumentError, ":provider's api_key must be a string or nil")

    unless is_map(Map.get(provider, :headers, %{})),
      do: raise(ArgumentError, ":provider's headers must be a map")

    unless is_nil(Map.get(provider, :api_key_header)) or
             is_binary(Map.get(provider, :api_key_header)),
           do: raise(ArgumentError, ":provider's api_key_header must be a header name or nil")

    unless is_nil(Map.get(provider, :model)) or is_binary(Map.get(provider, :model)),
      do: raise(ArgumentError, ":provider's model must be a string or nil")

    :ok
  end

  def validate_provider!(_provider) do
    raise ArgumentError,
          ":provider must be a map with name, type (:typesafe or :endpoint), base_url, " <>
            "api_key, headers and model"
  end
end
