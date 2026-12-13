defmodule Lemieux.CodexPooler do
  @moduledoc """
  A key-scoped Codex Pooler route for `Lemieux.Providers.ReqLLM`.

  Build a connection with `provider/2`, then call
  `Lemieux.Providers.ReqLLM.prepare/2` with `codex_pooler:ID` to fetch the
  pool's models once and validate the choice. The pool decides which IDs
  are available and how much context each gets. Rebuild the connection to
  refresh the catalogue. A pool key never authorizes direct OpenAI access.

  ReqLLM encodes tools, streams Responses and replays the transcript.
  A previous response ID only works on the upstream WebSocket that created
  it, so HTTP requests must carry the history with storage disabled.
  The pool publishes no tariff. Use request limits or pool-side quotas
  when a local dollar budget would require a price estimate.
  """
  @behaviour Lemieux.Provider.Route

  alias Lemieux.ModelSpec
  alias Lemieux.Provider
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.Request

  defmodule DiscoveryFailure do
    @moduledoc "Discovery or selection failed before a model request was sent."
    defexception [:reason, :status, :message]
  end

  @derive {Inspect, only: []}
  defstruct [:base_url, :api_key, :models]

  @type t :: %__MODULE__{
          base_url: String.t(),
          api_key: String.t() | nil,
          models: [map()] | nil
        }

  @doc """
  Builds a routed provider without I/O. Pass `:base_url` ending in `/v1`
  and `:api_key` explicitly. The second argument holds adapter settings
  such as timeouts and prompt caching.
  """
  @spec provider(connection :: keyword(), options :: keyword()) :: Provider.t()
  def provider(connection, options \\ []) do
    base_url = Keyword.fetch!(connection, :base_url)

    unless valid_base_url?(base_url) do
      raise ArgumentError, "Codex Pooler requires an http(s) API base URL ending in /v1"
    end

    route = %__MODULE__{
      base_url: String.trim_trailing(base_url, "/"),
      api_key: Keyword.get(connection, :api_key)
    }

    Adapter.new(Keyword.put(options, :route, {__MODULE__, route}))
  end

  @doc "Checks the SDK endpoint, allowing a reverse proxy path prefix."
  @spec valid_base_url?(url :: term()) :: boolean()
  def valid_base_url?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok,
       %URI{scheme: scheme, host: host, path: path, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" and is_binary(path) ->
        String.ends_with?(String.trim_trailing(path, "/"), "/v1")

      _ ->
        false
    end
  end

  def valid_base_url?(_url), do: false

  @impl true
  @spec ready(connection :: t()) :: {:ok, t()} | {:error, term()}
  def ready(%__MODULE__{models: models} = connection) when is_list(models), do: {:ok, connection}

  def ready(%__MODULE__{api_key: key} = connection) do
    if is_binary(key) and String.trim(key) != "" and not String.contains?(key, ["\r", "\n"]) do
      response =
        Req.get(connection.base_url <> "/models",
          auth: {:bearer, key},
          retry: false,
          redirect: false,
          connect_options: [timeout: 2_000],
          receive_timeout: 5_000
        )

      catalog(response, connection)
    else
      {:error,
       {:missing_api_key, "codex_pooler",
        "Codex Pooler needs a pool key. Set CODEX_POOLER_API_KEY or providers.codex_pooler.api_key."}}
    end
  end

  defp catalog({:ok, %{status: 200, body: %{"data" => entries}}}, connection)
       when is_list(entries) do
    models =
      for %{"id" => id} = entry <- entries,
          is_binary(id) and byte_size(id) in 1..200,
          Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9._:\/-]*\z/, id),
          entry["supports_streaming"] != false do
        Map.take(entry, ~w(id context_length supports_tools supports_reasoning))
      end

    case models do
      [] -> error(:no_models, "lists no usable streaming models for this key.")
      _ -> {:ok, %{connection | models: Enum.uniq_by(models, & &1["id"])}}
    end
  end

  defp catalog({:ok, %{status: 200}}, _connection),
    do: error(:invalid_catalog, "returned an invalid model list. Check the /v1 base URL.")

  defp catalog({:ok, %{status: status}}, _connection),
    do:
      error(
        :http_error,
        "model discovery returned HTTP #{status}. Check the base URL and pool key.",
        status
      )

  defp catalog({:error, _reason}, _connection),
    do:
      error(
        :connection_failed,
        "model discovery failed. Check the base URL and network connection."
      )

  @impl true
  @spec available_models(connection :: t(), options :: keyword()) :: [String.t()]
  def available_models(connection, options) do
    with true <- options[:provider] in [nil, "codex_pooler", :codex_pooler],
         true <- options[:scope] in [nil, :all, "codex_pooler", :codex_pooler],
         {:ok, ready} <- ready(connection) do
      for entry <- ready.models,
          not Enum.any?(Keyword.get(options, :require, []), &unsupported?(entry, &1)),
          do: ModelSpec.join("codex_pooler", entry["id"])
    else
      _ -> []
    end
  end

  defp unsupported?(_entry, {_capability, false}), do: false
  defp unsupported?(entry, {capability, _}), do: unsupported?(entry, capability)
  defp unsupported?(entry, :tools), do: entry["supports_tools"] == false
  defp unsupported?(entry, :reasoning), do: entry["supports_reasoning"] == false
  defp unsupported?(_entry, _capability), do: false

  @impl true
  @spec default_model(connection :: t()) :: {:ok, String.t()} | {:error, term()}
  def default_model(connection) do
    with {:ok, ready} <- ready(connection) do
      case available_models(ready, require: [:tools]) do
        [only] ->
          {:ok, only}

        [] ->
          error(:tools_unsupported, "lists no tool-capable models for this key.")

        choices ->
          examples = choices |> Enum.take(5) |> Enum.join(", ")

          error(
            :model_choice_required,
            "needs a model. Choose one with --model codex_pooler:ID (#{examples})."
          )
      end
    end
  end

  @impl true
  @spec validate_model(connection :: t(), spec :: String.t(), tools :: [term()]) ::
          :ok | {:error, term()}
  def validate_model(connection, spec, tools) do
    with {:ok, entry} <- entry(connection, spec) do
      if tools != [] and unsupported?(entry, :tools),
        do: error(:tools_unsupported, "reports that this model cannot use tools."),
        else: :ok
    end
  end

  defp entry(connection, "codex_pooler:" <> id) do
    with {:ok, ready} <- ready(connection) do
      case Enum.find(ready.models, &(&1["id"] == id)) do
        nil -> unavailable()
        model -> {:ok, model}
      end
    end
  end

  defp entry(_connection, _spec), do: unavailable()

  defp unavailable,
    do: error(:model_unavailable, "requires a streaming codex_pooler:ID listed for this key.")

  @impl true
  @spec context_window(connection :: t(), spec :: String.t()) :: pos_integer() | nil
  def context_window(connection, spec) do
    case entry(connection, spec) do
      {:ok, %{"context_length" => n}} when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  @impl true
  @spec reasoning_efforts(connection :: t(), spec :: String.t()) :: [String.t()]
  def reasoning_efforts(connection, spec) do
    # The pool advertises reasoning support, but no levels. Only offer
    # levels known for the exact Codex ID. Aliases can still take --effort.
    with {:ok, model} <- entry(connection, spec),
         false <- unsupported?(model, :reasoning) do
      Adapter.reasoning_efforts([], "openai_codex:" <> model["id"]) -- ["default"]
    else
      _ -> []
    end
  end

  @impl true
  @spec prompt_cache_key?(connection :: t(), request :: Request.t()) :: true
  def prompt_cache_key?(_connection, _request), do: true

  @impl true
  @spec target(connection :: t(), request :: Request.t(), options :: keyword()) ::
          {:ok, Provider.Route.target()} | {:error, term()}
  def target(connection, request, options) do
    with :ok <- validate_model(connection, request.model, request.tools),
         {:ok, model} <-
           ReqLLM.model(%{
             provider: :openai,
             id: ModelSpec.model_id(request.model),
             extra: %{wire: %{protocol: "openai_responses"}}
           }) do
      # A persisted request cannot supply the destination, key, headers or
      # continuation state. A pool alias may be unknown to the local catalog.
      generation =
        Keyword.take(options, [
          :temperature,
          :top_p,
          :max_tokens,
          :reasoning_effort,
          :prompt_cache_key,
          :receive_timeout,
          :stream_idle_timeout,
          :total_timeout,
          :max_retries
        ])

      {:ok,
       {model,
        generation ++
          [
            base_url: connection.base_url,
            api_key: connection.api_key,
            provider_options: [store: false]
          ]}}
    end
  end

  defp error(reason, message, status \\ nil),
    do:
      {:error,
       %DiscoveryFailure{reason: reason, status: status, message: "Codex Pooler " <> message}}
end
