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
  The native catalog supplies optional faster-service metadata, not model
  admission or a different Responses transport.

  Keep any charge reported with the response. Otherwise, compare measured
  usage at the exact requested ID's standard OpenAI API tariff, if known.
  That is not the pool's charge or a reservation for a local dollar budget.
  """
  @behaviour Lemieux.Provider.Route

  alias Lemieux.ModelSpec
  alias Lemieux.Provider
  alias Lemieux.Provider.Priority
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.Request
  alias Lemieux.Usage

  @wire_tiers %{"standard" => "default", "fast" => "priority", "ultrafast" => "ultrafast"}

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
      catalog(get(connection.base_url <> "/models", key), connection)
    else
      {:error,
       {:missing_api_key, "codex_pooler",
        "Codex Pooler needs a pool key. Set CODEX_POOLER_API_KEY or providers.codex_pooler.api_key."}}
    end
  end

  defp get(url, key) do
    Req.get(url,
      auth: {:bearer, key},
      retry: false,
      redirect: false,
      connect_options: [timeout: 2_000],
      receive_timeout: 5_000
    )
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
      [] ->
        error(:no_models, "lists no usable streaming models for this key.")

      _ ->
        {:ok,
         %{connection | models: with_fast_modes(Enum.uniq_by(models, & &1["id"]), connection)}}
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

  # The public catalog decides which models we can select. The native one
  # only augments the matching IDs and may be unavailable behind a proxy.
  defp with_fast_modes(models, connection) do
    url = String.replace_suffix(connection.base_url, "/v1", "/backend-api/codex/models")
    tiers = native_tiers(get(url, connection.api_key))
    Enum.map(models, &Map.put(&1, "fast_modes", Map.get(tiers, &1["id"], [])))
  end

  defp native_tiers({:ok, %{status: 200, body: %{"models" => models}}}) when is_list(models) do
    Map.new(for %{"slug" => slug} = model <- models, do: {slug, advertised_modes(model)})
  end

  defp native_tiers(_response), do: %{}

  defp advertised_modes(model) do
    tiers =
      for field <- ~w(service_tiers additional_speed_tiers),
          values = model[field],
          is_list(values),
          value <- values,
          do: tier_id(value)

    for {mode, aliases} <- [{"fast", ~w(fast priority)}, {"ultrafast", ~w(ultrafast)}],
        Enum.any?(aliases, &(&1 in tiers)),
        do: mode
  end

  defp tier_id(%{"id" => id}), do: id
  defp tier_id(value), do: value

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
    with {:ok, entry} <- entry(connection, spec), do: validate_tools(entry, tools)
  end

  defp validate_tools(entry, tools) do
    if tools != [] and unsupported?(entry, :tools),
      do: error(:tools_unsupported, "reports that this model cannot use tools."),
      else: :ok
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
    case entry(connection, spec) do
      {:ok, model} -> efforts(model)
      _ -> []
    end
  end

  defp efforts(model) do
    if unsupported?(model, :reasoning),
      do: [],
      else:
        Adapter.reasoning_efforts([], "openai_codex:" <> model["id"]) -- ["default", "persistent"]
  end

  @impl true
  @spec fast_modes(connection :: t(), spec :: String.t()) :: [String.t()]
  def fast_modes(connection, spec) do
    case entry(connection, spec) do
      {:ok, %{"fast_modes" => modes}} -> modes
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
    with {:ok, entry} <- entry(connection, request.model),
         :ok <- validate_tools(entry, request.tools),
         :ok <- validate_effort(entry, request.model, options[:reasoning_effort]),
         {:ok, tier} <- service_tier(entry, request.model, options),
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

      # A transparent HTTP retry would consume another Pooler attempt
      # without consulting the timed session's clock or request allowance.
      # Let the session handle retries so each attempt is recorded.
      generation =
        if request.context[:time_limited?],
          do: Keyword.put(generation, :max_retries, 0),
          else: generation

      {:ok,
       {model,
        generation ++
          [
            base_url: connection.base_url,
            api_key: connection.api_key,
            provider_options: provider_options(tier)
          ]}}
    end
  end

  # Public Responses rejects the experimental payload needed by persistent
  # reasoning even when the OpenAI catalog supports it for the same ID.
  defp validate_effort(entry, spec, effort) when effort in ["persistent", :persistent],
    do:
      {:error, {:reasoning_effort_unsupported, spec, "persistent", ["default" | efforts(entry)]}}

  defp validate_effort(_entry, _spec, _effort), do: :ok

  defp service_tier(entry, spec, options) do
    modes = Map.get(entry, "fast_modes", [])

    case Priority.requested(options) do
      nil ->
        {:ok, nil}

      "standard" ->
        {:ok, @wire_tiers["standard"]}

      mode ->
        if mode in modes,
          do: {:ok, Map.fetch!(@wire_tiers, mode)},
          else: {:error, {:fast_mode_unsupported, spec, mode, modes}}
    end
  end

  defp provider_options(nil), do: [store: false]
  defp provider_options(tier), do: [store: false, service_tier: tier]

  @impl true
  @spec finish_stream(
          connection :: t(),
          result :: Provider.Route.result(),
          reference :: reference()
        ) ::
          Provider.Route.result()
  def finish_stream(
        _connection,
        {:ok, %ReqLLM.Response{model: id, usage: usage} = response},
        _ref
      )
      when is_binary(id) and is_map(usage) do
    # `id` is the transport's requested model, not attestation of what served
    # the request. Price standard API service independently of the pool's tier.
    context = %{api: "realtime", service_tier: "default", regional_processing: false}

    with nil <- Usage.cost_usd(usage),
         {:ok, catalog} <- LLMDB.model(:openai, id, match: :exact),
         {:ok, %{currency: "USD", total: total}} when total >= 0 <-
           ReqLLM.Billing.calculate(usage, catalog, context) do
      usage =
        Map.merge(usage, %{
          cost_usd: total,
          cost_basis: "api_equivalent",
          cost_reference: "openai:" <> id,
          pricing: %{status: "api_equivalent", currency: "USD", total: total}
        })

      {:ok, %{response | usage: usage}}
    else
      _ -> {:ok, response}
    end
  end

  def finish_stream(_connection, result, _ref), do: result

  defp error(reason, message, status \\ nil),
    do:
      {:error,
       %DiscoveryFailure{reason: reason, status: status, message: "Codex Pooler " <> message}}
end
