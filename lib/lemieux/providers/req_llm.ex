defmodule Lemieux.Providers.ReqLLM do
  @moduledoc """
  The `Lemieux.Provider` that actually talks to a model, through `req_llm`.

  This adapter translates a `Lemieux.Request` into a `ReqLLM.Context`,
  streams the answer, and translates the events back. It owns preflight
  checks and the direct pricing policy used by Lemieux budgets. The
  `req_llm` library owns authentication, retries, SSE framing and provider
  wire formats.

  ## Provider encoding stays in req_llm

  The model is a `req_llm` specification string, and every provider that
  library supports works through this module unchanged. Development targets
  Anthropic because that is what the first host bills against, but request
  encoding and transport remain that dependency's responsibility.

  Deterministic provider rejection rules are still preflighted here when
  `req_llm` does not expose them as capabilities. Anthropic, for example,
  rejects top-level schema combinators on custom tools. Letting that reach the
  network spends a request only to get a `400` whose tool index hides the
  offending dynamic or MCP tool; the local check names it instead. It does not
  rewrite the schema, so providers that accept the full JSON Schema continue
  to receive it unchanged.

  ## API key preflight

  For providers that require an API key, `run/3` and `validate_model/3`
  resolve it up front and return `{:error, {:missing_api_key, provider, hint}}`
  when it is absent. Google Vertex uses ReqLLM's OAuth flow, which resolves
  Application Default Credentials or explicit OAuth credentials when the
  request runs.

  ## Gateways use the API base URL

  A host routes every model request through an API-compatible gateway with
  `new(base_url: url)`. `req_llm` still chooses the provider wire protocol and
  appends that provider's endpoint path, so this is a provider API base rather
  than an HTTP CONNECT forward proxy. It is provider state, not session
  configuration: transcripts never retain deployment URLs or credentials
  embedded in them, and a resumed session uses the provider its host supplies
  now.

  ## A route replaces the catalog and the destination

  `new(route: {module, state})` hands discovery, selection, validation, the
  wire target, the context window and the reasoning-effort menu to a
  `Lemieux.Provider.Route`; this adapter still owns every inference request
  through ReqLLM. A routed adapter accepts only what its route advertises and
  cannot fall back to direct-provider credentials or URLs, which is why
  `:route` refuses to combine with them. Each gateway builds its own pair,
  keeping the adapter out of a compile cycle with any destination. The route's state
  is private host state, like a key.

  ## API-compatible transports stay host policy

  Some services expose a model catalog and credential under their own
  `req_llm` provider while accepting requests through another provider's wire
  protocol. A host can describe that deployment with `:transport_routes`.
  Lemieux still validates, accounts for and records the logical model; only
  the model specification used for the HTTP request changes. A route may name
  a `:credential_provider` when the logical provider deliberately shares an
  established `req_llm` credential identity. This keeps an endpoint and its
  credential scoped to that provider when an interactive session later
  switches models.

  ## Reasoning effort crosses one type boundary

  Lemieux keeps reasoning efforts as strings because they are user-facing,
  persisted in transcripts and restored across releases. `req_llm` validates
  the request option against canonical atoms. Normalize at this adapter's
  request boundary: converting earlier would put atoms into the durable
  session contract, while forwarding the string makes providers such as Z.AI
  reject the request before any HTTP call is made.

  ## Provider-scoped credentials

  An interactive session may switch providers, so a scalar `:api_key` is not
  enough information: ReqLLM treats it as the key for whichever provider is
  being asked, which can make every catalog provider look configured and can
  send the key to the wrong service after a model change. Multi-provider hosts
  pass `api_keys: %{provider => key}` instead. Discovery and requests then use
  only the key belonging to the logical provider.

  A legacy scalar key remains supported for fixed-provider embedders. Pair it
  with `api_key_provider: :anthropic` when model changes are possible; a
  provider mismatch is rejected before a request. Unscoped scalar keys no
  longer widen all-provider discovery, although a caller may still make an
  explicitly scoped catalog query while migrating.

  ## A model on the person's own machine

  Three things are different about `ollama:` models, the ones an Ollama
  daemon the person runs serves. None of them applies to a request a host
  routes elsewhere (`:route`, or a `:transport_routes` entry for `ollama`).

  **Its answer has no end of its own.** `req_llm` asks for a model's
  published output limit when a request sets none, and a hosted API stops an
  answer at its model's own maximum. A local model has neither: Ollama
  generates until the model stops, and shifts its window rather than stop
  when the answer fills it. A model that fell into repeating itself wrote
  the same sentence 305 times over fifteen minutes before anybody stopped
  it — the stream-idle limit never fires while tokens flow, and turn and
  request limits count requests, not tokens. So a local request carries
  `max_tokens: 16_384` (`:local_max_tokens`) unless the request, the host or
  the catalog set a limit: room for a long file written in one call, with
  thinking first. That is a bound, not a cure: at the 18 tokens a second
  that model managed, 16,384 tokens still take about fifteen minutes. Until
  then the only bound was a person stopping it.

  Other models without a published limit get no default here, because their
  servers already bound an answer and some refuse a larger bound outright.
  vLLM refuses a request whose prompt plus `max_tokens` exceeds its window,
  so with 16,384 reserved a 16k-window server would refuse every request.
  OpenAI refuses `max_tokens` from its reasoning models, and an uncatalogued
  model's name is all `req_llm` has to tell one by.

  **The first token can be minutes away.** Ollama sends nothing while it
  reads a prompt, and a cold 27B model took 324 seconds over a 32,000-token
  one. A silence that long means a stalled stream from a hosted API and a
  model still reading from a local one, so a local request's transport and
  stream-idle limits are raised to at least `:local_idle_timeout`
  (15 minutes) and never lowered. `req_llm` keeps one stream-idle timer for
  the whole answer, which is why the option is not called a first-token
  timeout: the gap allowed between later tokens is that long too. A local
  daemon that fails mid-answer closes the stream rather than going quiet,
  which ends it at once. It is still a check on progress, not a clock on
  the whole answer: an answer that keeps arriving is never cut.

  **Its window is the daemon's, and nobody publishes it.** Ollama sizes the
  window when it loads a model and drops what does not fit without an error,
  so `context_window/2` asks the daemon (`Lemieux.Providers.OllamaWindow`)
  rather than the catalog, and every answer is followed by a
  `{:context_window, tokens}` event saying what the daemon served it with.
  `ollama_window: false` turns both lookups off.
  """

  @behaviour Lemieux.Provider

  alias Lemieux.ModelSpec
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Provider.Interrupted
  alias Lemieux.Provider.Priority
  alias Lemieux.Provider.Route
  alias Lemieux.Providers.ModelList
  alias Lemieux.Providers.OllamaWindow
  alias Lemieux.Providers.ReqLLM.Connection
  alias Lemieux.Providers.ReqLLM.History
  alias Lemieux.Providers.ReqLLM.State
  alias Lemieux.Providers.ReqLLM.Streaming
  alias Lemieux.Providers.ReqLLM.Wire

  alias Lemieux.Providers.ReqLLM.PriceBands
  alias Lemieux.Providers.ReqLLM.Pricing
  alias Lemieux.Providers.ReqLLM.PromptCache
  alias Lemieux.Request
  alias Lemieux.Tool
  alias ReqLLM.Context
  alias ReqLLM.Provider.Options, as: ProviderOptions
  alias ReqLLM.Providers.OpenAI

  @anthropic_forbidden_top_level_schema_keywords ~w(oneOf allOf anyOf)

  @doc """
  Builds the provider.

  ## Options

    * `:route` — a `{module, state}` pair implementing `Lemieux.Provider.Route`.
      Makes that route the sole inference destination and catalogue authority.
      Mutually exclusive with direct credentials, base URLs and transport routes.
      The shipped gateway route builds this pair itself: see
      `Lemieux.Ixway.provider/2`.
    * `:api_key` — overrides the key `req_llm` would resolve from the
      environment for a fixed-provider embedder. Pair it with
      `:api_key_provider` if a session may switch models.
    * `:api_key_defaults` — provider-scoped personal defaults used only when
      ReqLLM has no ambient key. Unlike `:api_keys`, absent entries retain
      ordinary environment and local-provider discovery. A saved vLLM key
      takes precedence over the shared `OPENAI_API_KEY`.
    * `:api_key_provider` — binds a scalar `:api_key` to one logical provider
      and rejects attempts to spend it elsewhere.
    * `:api_keys` — a map of logical provider names to keys. This is the
      multi-provider form: catalog discovery and requests are scoped to the
      matching entry, and absent entries do not fall through to ambient keys.
    * `:base_url` — replaces the selected provider's API base URL. Use this for
      an API-compatible gateway or model proxy; `req_llm` appends the
      provider-specific request path.
    * `:base_urls` — a map of logical provider names to API bases. A global
      `:base_url` takes precedence. Omitted providers use their usual defaults.
    * `:transport_routes` — maps a logical provider name to a keyword list
      containing the API-compatible `:provider`, default `:base_url` and an
      optional `:credential_provider`. The logical provider still owns model
      metadata and the route's credential lookup result. An OpenAI transport
      may pin `:wire_protocol` to `"openai_chat"` or `"openai_responses"` so
      catalog changes cannot select a different endpoint or encoding. The
      pin retains catalog capabilities; unknown models remain unqualified.
      `:discover_context_window` reads the model's served context window from
      the route's `/models` list using the same base URL and API key as chat.
      A route with a `:model_provider` atom accepts IDs outside the catalog
      under that logical identity. `:default_api_key` supplies a route-specific
      fallback value for a transport that requires one on a keyless server.
    * `:prompt_caching` — `:auto` (default) adds short-lived checkpoints
      and session affinity on supported requests. `:provider_default` leaves
      the choice to explicit options and the provider. `:off` omits cache
      hints and suppresses writes where supported. A provider may still
      cache automatically. A request param overrides this setting.
    * `:response_metadata` — host-only keyword options: `headers: []` selects
      response headers to disclose, and `model_header: nil` optionally names
      the gateway's resolved-model header. The adapter emits an ephemeral
      `{:response_metadata, map}` before returning an error or emitting a
      terminal event. Headers default to none and missing facts stay nil.
      The selected headers are not persisted by Lemieux; hosts choose their
      own audit storage and must not select credential-bearing headers.
      Ixway key and receipt headers are always removed even if selected.
    * `:catalog_fallbacks` — model specifications a host has confirmed but the
      bundled catalog does not yet contain. A fallback is advertised only
      when ordinary discovery found another reachable model for its provider.
    * `:configured_models` — explicit model choices the host offers alongside
      catalog discovery. The same connection preflight used when
      switching models also checks these choices.
      An ID absent from the catalog can still be used for chat and tool
      calling, as when the same ID is selected directly.
    * `:propagate_trace_context` — when true, injects the active W3C trace
      context into provider HTTP headers without replacing an explicit host
      `traceparent` or `tracestate`. Keep this false unless the configured
      endpoint is a trusted gateway such as Ixway.
    * `:receive_timeout` — how long the connection may go quiet before it is
      a failure. Defaults to `:infinity` rather than `req_llm`'s thirty
      seconds: a reasoning model asked a long question sends nothing until it
      has thought. A live `gpt-5.6` reflection at medium effort failed on
      thirty seconds, and `gpt-6.1-sol` at xhigh on the two minutes that
      followed. Lower it deliberately if a stalled request should fail fast.
    * `:stream_idle_timeout` — how long a stream may go without semantic
      progress, including before its first chunk, which is what bounds a
      request that never answers. Defaults to five minutes when
      `:receive_timeout` is not given either, unless
      `config :req_llm, stream_idle_timeout: ...` names one; a host that
      sets `:receive_timeout` alone keeps `req_llm`'s behaviour for it,
      which applies it to semantic progress too. `lmx` uses the default pair.
    * `:local_max_tokens` — the `max_tokens` a request to an `ollama:` model
      carries when neither it, the host's options nor the catalog sets an
      output limit. Defaults to #{State.default_local_max_tokens()}; `nil` sends none,
      leaving the answer unbounded. Other models get no default: the
      moduledoc says why.
    * `:local_idle_timeout` — the least an `ollama:` request's
      `:receive_timeout` and `:stream_idle_timeout` are raised to, in
      milliseconds, because a local model sends nothing until it has read
      the whole prompt. It covers the whole answer, not only its first
      token. Defaults to fifteen minutes; `nil` leaves them as configured.
    * `:ollama_window` — whether to ask a local Ollama daemon what window it
      serves a model with (`Lemieux.Providers.OllamaWindow`). Defaults to
      `true`; with `false`, `context_window/2` answers `nil` for `ollama:`
      models and no `{:context_window, _}` event follows an answer.
    * `:discover_context_window` — overrides model-list discovery by logical
      provider name, for example `%{"openai" => true}`. Direct vLLM models and
      transport routes that opt in are discovered by default. This uses the
      selected connection's inference endpoint and credentials. Returns to
      catalog metadata when the endpoint cannot supply the window.
    * any other option is passed to `req_llm` on every request.
  """
  @spec new(opts :: keyword()) :: Lemieux.Provider.t()
  def new(opts \\ []) when is_list(opts), do: {__MODULE__, Connection.build_state(opts)}

  @doc "The route `provider` sends every request through, or `nil` for a direct connection."
  @spec route(provider :: Lemieux.Provider.t()) :: Route.t() | nil
  def route({__MODULE__, %State{route: route}}), do: route
  def route(_provider), do: nil

  @doc """
  Readies a routed provider's route without choosing a model
  (`Lemieux.Provider.Route.ready/1`), for a host that wants the route's
  discovery under way before it knows which model the session starts on.

  A direct connection, and any other provider, is ready as it is.
  """
  @spec ready(provider :: Lemieux.Provider.t()) ::
          {:ok, Lemieux.Provider.t()} | {:error, term()}
  def ready({__MODULE__, %State{route: route} = state}) when not is_nil(route) do
    with {:ok, route} <- Route.ready(route), do: {:ok, {__MODULE__, %{state | route: route}}}
  end

  def ready(provider), do: {:ok, provider}

  @doc """
  Prepares a provider for a session starting on `model`: a routed one has
  its route readied and the model resolved and checked by
  `Lemieux.Provider.Route.prepare/2`; a direct connection, and any other
  provider, is returned as it is with the model unchanged.

  Returns the provider to start the session with — the route's state may
  now hold what it discovered — and the model the session should record,
  which is where `NAME:@default` becomes a model name.
  """
  @spec prepare(provider :: Lemieux.Provider.t(), model :: String.t()) ::
          {:ok, Lemieux.Provider.t(), String.t()} | {:error, term()}
  def prepare({__MODULE__, %State{route: route} = state}, model)
      when not is_nil(route) and is_binary(model) do
    with {:ok, route, model} <- Route.prepare(route, model),
         do: {:ok, {__MODULE__, %{state | route: route}}, model}
  end

  def prepare(provider, model) when is_binary(model), do: {:ok, provider, model}

  @impl Lemieux.Provider
  def available_models(%State{route: route}, opts) when not is_nil(route),
    do: Route.available_models(route, opts)

  def available_models(provider_state, opts) do
    state = Connection.normalize_state(provider_state)
    options = Keyword.merge(state.options, opts)

    discovered =
      Enum.uniq(
        Connection.discover_models(state, opts) ++ Connection.configured_models(state, options)
      )

    reachable = discovered |> Enum.map(&ModelSpec.provider/1) |> MapSet.new()

    fallbacks =
      options
      |> Keyword.get(:catalog_fallbacks, [])
      |> Enum.filter(&MapSet.member?(reachable, ModelSpec.provider(&1)))
      |> Enum.reject(&(&1 in discovered))

    discovered ++ fallbacks
  end

  # General-purpose models whose Responses API accepts explicit Standard.
  # The picker uses the catalog's Responses capability and accepts the
  # connection's configured API base URL.
  @standard_access_models ~w(gpt-6-sol gpt-6-luna gpt-6.2-astra gpt-6.2-sol gpt-6.1-sol gpt-6.1-terra gpt-6-astra)

  @impl Lemieux.Provider
  def model_metadata(%State{route: route}) when not is_nil(route),
    do: Route.model_metadata(route)

  def model_metadata(provider_state) do
    state = Connection.normalize_state(provider_state)

    for id <- @standard_access_models,
        spec = "openai:" <> id,
        advertise_standard_access?(spec, state),
        into: %{},
        do: {spec, %{standard_access?: true}}
  end

  defp advertise_standard_access?(spec, state) do
    with {:ok, model} <- standard_access_model(spec, state.options),
         {:ok, options} <- Connection.options_for_model(state, model),
         :ok <- Connection.check_key(model, options) do
      true
    else
      _other -> false
    end
  end

  defp standard_access_model("openai:" <> id = spec, options)
       when id in @standard_access_models do
    with nil <- get_in(options, [:transport_routes, "openai"]),
         {:ok, %{id: ^id} = resolved} <- Connection.model(spec, options),
         {:ok, :openai_responses, _, _} <- ReqLLM.RequestPlan.openai_surface(resolved) do
      {:ok, resolved}
    else
      _other -> :unsupported
    end
  end

  defp standard_access_model(_spec, _options), do: :unsupported

  @impl Lemieux.Provider
  def validate_model(%State{route: route}, spec, tools) when not is_nil(route),
    do: Route.validate_model(route, spec, tools)

  def validate_model(provider_state, spec, tools) do
    state = Connection.normalize_state(provider_state)

    with {:ok, model} <- Connection.model(spec, state.options),
         {:ok, options} <- Connection.validated_connection(state, model, spec) do
      check_tools(model, Request.new(spec, tools: tools), options)
    end
  end

  @impl Lemieux.Provider
  def reasoning_efforts(%State{route: route}, spec) when not is_nil(route),
    do: route |> Route.reasoning_efforts(spec) |> with_default_effort()

  def reasoning_efforts(state, spec) do
    options = Connection.normalize_state(state).options

    case Connection.model(spec) do
      {:ok, model} -> reasoning_choices(model, options)
      {:error, _reason} -> []
    end
  rescue
    # Capability discovery must not make a model unusable when the catalog is
    # unavailable or an older database has an unexpected shape.
    _error -> []
  end

  defp reasoning_choices(model, options) do
    efforts = List.delete(effort_values(model), "persistent")
    modes = if persistent_supported?(model, options), do: ["persistent"], else: []
    with_default_effort(efforts ++ modes)
  end

  # Codex inherits OpenAI's catalog entries, but its adapter has a different
  # option schema. The published ReqLLM may also predate the catalog feature.
  defp persistent_supported?(%{provider: :openai, extra: extra} = model, options) do
    with nil <- get_in(options, [:transport_routes, "openai"]),
         %{"supported" => true, "apis" => apis} <-
           get_in(extra, ["experimental", "modes", "persistent"]),
         true <- is_list(apis) and "responses" in apis,
         {:ok, :openai_responses, _, _} <- ReqLLM.RequestPlan.openai_surface(model) do
      :persistent_reasoning in OpenAI.supported_provider_options()
    else
      _ -> false
    end
  end

  defp persistent_supported?(_model, _options), do: false

  @impl Lemieux.Provider
  def run(provider_state, %Request{} = request, emit) do
    state = Connection.normalize_state(provider_state)
    {mode, params} = Keyword.pop(request.params, :prompt_caching, state.prompt_caching)

    run_request(
      %{state | prompt_caching: PromptCache.mode!(mode)},
      %{request | params: params},
      emit
    )
  end

  defp run_request(%State{route: route, options: options} = state, %Request{} = request, emit)
       when not is_nil(route) do
    with :ok <- routed_access(request),
         :ok <- routed_fast_mode(route, request),
         {:ok, {target, options}} <-
           Route.target(route, request, Keyword.merge(options, request.params)) do
      Streaming.routed(request, target, options, emit, state)
    end
  end

  defp run_request(state, request, emit) do
    with {:ok, model} <- Connection.model(request.model, state.options),
         {:ok, options} <- Connection.options_for_model(state, model),
         :ok <- Connection.check_key(model, options),
         :ok <- Connection.check_route_key(model, options),
         :ok <- check_tools(model, request, options) do
      Streaming.stream(request, model, options, emit, state)
    end
  end

  defp routed_access(request) do
    if request.params[:standard_access] == true,
      do: {:error, {:standard_access_unsupported, request.model}},
      else: :ok
  end

  # Catalog modes carry the actual wire value. Do not infer support from a
  # model name, or offer tiers on gateways whose transport contract is unknown.
  @impl Lemieux.Provider
  def fast_modes(state, spec) do
    case Connection.normalize_state(state) do
      %State{route: nil} = direct ->
        options = Connection.endpoint_options(direct, ModelSpec.provider(spec))

        if fast_transport?(options, spec),
          do: Enum.filter(["fast", "ultrafast"], &(not is_nil(fast_tier(spec, &1)))),
          else: []

      %State{route: route} ->
        Route.fast_modes(route, spec)
    end
  end

  @impl Lemieux.Provider
  def priority_tiers(state, spec) do
    case Connection.normalize_state(state) do
      %State{route: nil} = direct ->
        options = Connection.endpoint_options(direct, ModelSpec.provider(spec))

        for {mode, _wire} <- direct_priorities(spec, options),
            do: {mode, priority_description(ModelSpec.provider(spec), mode)}

      %State{route: route} ->
        Route.priority_tiers(route, spec)
    end
  end

  # Require an affirmative wire mapping for an optional tier. Billing data
  # may list a Flex rate for models whose API rejects Flex requests.
  defp direct_priorities(spec, options) do
    with true <- fast_transport?(options, spec),
         {:ok, %{provider: provider, extra: extra}} <- Connection.model(spec),
         true <- provider in [:openai, :openai_codex, :amazon_bedrock, :groq] do
      standard = if provider == :groq, do: "on_demand", else: "default"

      for mode <- ~w(flex fast ultrafast),
          tier =
            get_in(extra || %{}, [
              "experimental",
              "modes",
              mode,
              "provider",
              "body",
              "service_tier"
            ]),
          tier in priority_wires(mode, provider),
          into: %{"standard" => standard},
          do: {mode, tier}
    else
      _unknown -> %{"standard" => nil}
    end
  end

  defp priority_wires("flex", provider) when provider in [:openai, :amazon_bedrock, :groq],
    do: ["flex"]

  defp priority_wires("fast", :groq), do: ["performance"]
  defp priority_wires("fast", _provider), do: ["fast", "priority"]
  defp priority_wires("ultrafast", _provider), do: ["ultrafast"]
  defp priority_wires(_mode, _provider), do: []

  defp priority_description("openai", "flex"),
    do: "OpenAI Flex · slower processing and variable availability"

  defp priority_description("amazon_bedrock", "flex"),
    do: "Bedrock Flex · for latency-tolerant workloads"

  defp priority_description("groq", "flex"),
    do: "Groq Flex · dynamic capacity with immediate rejection when busy"

  defp priority_description(_provider, "standard"), do: "Use the connection's standard service"
  defp priority_description(_provider, _mode), do: "Request this connection's service tier"

  defp routed_fast_mode(route, request) do
    mode = Keyword.get(request.params, :fast_mode, "off")
    supported = Route.fast_modes(route, request.model)
    priorities = Enum.map(Route.priority_tiers(route, request.model), &elem(&1, 0))

    case Keyword.get(request.params, :priority) do
      nil when mode == "off" ->
        :ok

      nil ->
        if mode in supported,
          do: :ok,
          else: {:error, {:fast_mode_unsupported, request.model, mode, supported}}

      priority ->
        if priority in priorities,
          do: :ok,
          else: {:error, {:priority_unsupported, request.model, priority, priorities}}
    end
  end

  defp fast_tier(spec, mode) do
    with {:ok, %{provider: provider, extra: extra}} <- Connection.model(spec),
         true <- provider in [:openai, :openai_codex] do
      case get_in(extra || %{}, [
             "experimental",
             "modes",
             mode,
             "provider",
             "body",
             "service_tier"
           ]) do
        tier when is_binary(tier) and tier != "" -> tier
        _unsupported -> nil
      end
    else
      _unsupported -> nil
    end
  end

  defp fast_transport?(options, spec),
    do:
      is_nil(Keyword.get(options, :base_url)) and
        not Map.has_key?(Keyword.get(options, :transport_routes, %{}), ModelSpec.provider(spec))

  defp fast_options(options, spec) do
    case Keyword.pop(options, :fast_mode) do
      {nil, options} ->
        options

      {"off", options} ->
        Keyword.delete(options, :service_tier)

      {mode, options} ->
        tier = if fast_transport?(options, spec), do: fast_tier(spec, mode)
        put_fast_tier(options, tier)
    end
  end

  defp put_fast_tier(options, nil), do: Keyword.delete(options, :service_tier)
  defp put_fast_tier(options, tier), do: Keyword.put(options, :service_tier, tier)

  @doc false
  @spec request_target(spec :: String.t(), options :: keyword() | {module(), State.t()}) ::
          {:ok, {ReqLLM.model_input(), keyword()}} | {:error, term()}
  def request_target(spec, {__MODULE__, %State{route: nil} = state}) do
    request_target(spec, Connection.endpoint_options(state, ModelSpec.provider(spec)))
  end

  def request_target(spec, options) when is_binary(spec) and is_list(options) do
    routes = Keyword.get(options, :transport_routes, %{})

    with {:ok, {provider, model_id}} <- ModelSpec.split(spec),
         {:ok, options} <- reasoning_mode(spec, options),
         {:ok, options} <- standard_access_options(spec, options),
         {:ok, options} <- priority_options(options, spec) do
      request_target(
        spec,
        model_id,
        Map.get(routes, provider),
        Connection.request_options(options)
      )
    else
      :error -> {:error, {:invalid_model_spec, spec}}
      {:error, _reason} = error -> error
    end
  end

  # "persistent" shares the session's mutually exclusive effort picker and
  # durable selection. ReqLLM needs a mode instead of a fixed effort. Let it
  # supply the clock and deadline, with the transcript owning continuation.
  defp reasoning_mode(spec, options) do
    case Keyword.fetch(options, :reasoning_effort) do
      {:ok, effort} when effort in ["persistent", :persistent] ->
        with {:ok, model} <- Connection.model(spec), do: persistent_options(model, spec, options)

      _ ->
        {:ok, options}
    end
  end

  defp persistent_options(model, spec, options) do
    choices = reasoning_choices(model, options)

    if "persistent" in choices do
      nested = Keyword.get(options, :provider_options, [])
      params = Keyword.merge(nested, persistent_reasoning: true, store: false)

      {:ok,
       options |> Keyword.delete(:reasoning_effort) |> Keyword.put(:provider_options, params)}
    else
      {:error, {:reasoning_effort_unsupported, spec, "persistent", choices}}
    end
  end

  defp standard_access_options(spec, options) do
    case Keyword.pop(options, :standard_access) do
      {true, options} ->
        if match?({:ok, _model}, standard_access_model(spec, options)) do
          nested = Keyword.get(options, :provider_options, [])
          params = Keyword.put(nested, :access_programs, %{"cyber" => "standard"})

          {:ok,
           options |> Keyword.delete(:access_programs) |> Keyword.put(:provider_options, params)}
        else
          {:error, {:standard_access_unsupported, spec}}
        end

      {_unset, options} ->
        {:ok, options}
    end
  end

  defp priority_options(options, spec) do
    case Keyword.fetch(options, :priority) do
      :error ->
        {:ok, fast_options(options, spec)}

      {:ok, priority} ->
        tiers = direct_priorities(spec, options)

        case Map.fetch(tiers, priority) do
          {:ok, wire} ->
            {:ok, options |> Priority.clear() |> clear_nested_tier() |> put_fast_tier(wire)}

          :error ->
            {:error, {:priority_unsupported, spec, priority, Map.keys(tiers)}}
        end
    end
  end

  defp clear_nested_tier(options) do
    case Keyword.fetch(options, :provider_options) do
      {:ok, nested} when is_list(nested) ->
        Keyword.put(options, :provider_options, Keyword.delete(nested, :service_tier))

      _other ->
        options
    end
  end

  defp request_target(spec, _model_id, nil, options), do: {:ok, {spec, options}}

  defp request_target(spec, model_id, route, options) when is_list(route) do
    with target_provider when is_binary(target_provider) <- Keyword.get(route, :provider),
         {:ok, logical_model} <- Connection.routed_model(spec, model_id, route),
         {:ok, key} <- Connection.route_api_key(logical_model, route, options),
         {:ok, target} <- transport_target(target_provider, model_id, route) do
      routed_options =
        route
        |> Keyword.drop([
          :provider,
          :credential_provider,
          :wire_protocol,
          :default_api_key,
          :model_provider,
          :discover_context_window
        ])
        |> Keyword.merge(options)
        |> Keyword.put(:api_key, key)

      {:ok, {target, routed_options}}
    else
      nil -> {:error, {:invalid_transport_route, spec}}
      {:error, error} -> {:error, error}
    end
  end

  defp request_target(spec, _model_id, _route, _options),
    do: {:error, {:invalid_transport_route, spec}}

  defp transport_target(provider, model_id, route) do
    case Keyword.get(route, :wire_protocol) do
      nil ->
        {:ok, ModelSpec.join(provider, model_id)}

      protocol when provider == "openai" and protocol in ["openai_chat", "openai_responses"] ->
        with {:ok, model} <- ReqLLM.model(ModelSpec.join(provider, model_id)) do
          extra = Map.put(model.extra || %{}, :wire, %{protocol: protocol})
          ReqLLM.model(%{model | extra: extra})
        end

      _ ->
        {:error, {:invalid_transport_route, ModelSpec.join(provider, model_id)}}
    end
  end

  @impl Lemieux.Provider
  def compaction_price_tiers(provider_state, %Request{model: spec, params: params}) do
    with %State{route: nil} = state <- Connection.normalize_state(provider_state),
         provider when provider in ["openai", "google"] <- ModelSpec.provider(spec),
         options = Connection.endpoint_options(state, provider),
         true <- standard_prices?(options, spec) and standard_prices?(params, spec),
         {:ok, model} <- Connection.model(spec, options),
         ^spec <- ModelSpec.join(Atom.to_string(model.provider), model.id) do
      PriceBands.from_model(model)
    else
      _custom_or_unknown -> []
    end
  end

  defp standard_prices?(options, spec) do
    fast_transport?(options, spec) and
      Priority.requested(options) in [nil, "standard"] and
      options[:service_tier] in [nil, "default", "standard"] and
      options[:provider_options] in [nil, []] and
      options[:regional_processing] in [nil, false] and
      is_nil(options[:pricing_context]) and is_nil(options[:cached_content]) and
      is_nil(options[:req_http_options])
  end

  @impl Lemieux.Provider
  def estimate_cost(%State{route: route}, %Request{} = request) when not is_nil(route),
    do: Route.estimate_cost(route, request)

  def estimate_cost(state, %Request{} = request) do
    state = Connection.normalize_state(state)

    options = Connection.endpoint_options(state, ModelSpec.provider(request.model))

    case Connection.model(request.model, Keyword.merge(options, request.params)) do
      {:ok, model} ->
        options =
          options
          |> PromptCache.options(model.provider)
          |> Keyword.merge(PromptCache.options(request.params, model.provider))
          |> fast_options(request.model)

        mode = PromptCache.mode!(Keyword.get(options, :prompt_caching, state.prompt_caching))
        policy = PromptCache.policy(request, model, options, mode, nil, request.model)
        Pricing.estimate(request, model, options, policy)

      _unknown ->
        nil
    end
  end

  @doc """
  Adds direct-route pricing and reporting provenance without changing token counts.

  Subscription catalog prices are API-equivalent comparisons, never evidence
  of an incremental cash charge or remaining quota. A missing USD tariff
  stays unknown (in particular Z.AI credits are not dollars). Numeric costs
  remain available to existing budget guards, with their basis retained in
  the transcript and interactive display. Routed hosts own their own pricing.

  ReqLLM synthesizes canonical cache zeroes even when a provider omitted the
  counters. Only positive counts, explicit reporting metadata, or retained
  native details establish availability; a synthetic zero is not a zero hit.
  """
  @spec account_usage(usage :: map(), model :: String.t()) :: map()
  def account_usage(usage, model), do: Pricing.account_usage(Streaming.json(usage), model)

  @doc """
  Prices reported usage at the model's list rates when `req_llm` left it
  unpriced, and says so.

  The usage comes back with `"cost_usd"` set and `"pricing"` reading
  `%{"status" => "list_rates", "currency" => "USD", "total" => cost}`, so a
  host can tell the number from one `req_llm` priced (`"priced"`). Why list
  rates stand in, and what they assume, is explained in the adapter’s
  pricing module.

  Left exactly as reported when `req_llm` did price it; when the model has
  no usable list rates (none, negative, or not in USD); or when the usage is
  not whole — an input or output count the provider did not report, or cache
  counts that do not add up, which `req_llm` records as `usage_reported` and
  `billing_usage_complete`. An unknown cost stays unknown rather than
  becoming a number: under a cap, a session whose spend is unknown stops,
  which is the safe direction.

  Public because it is a rule rather than plumbing, worth testing without a
  network.
  """
  @spec price_at_list_rates(usage :: map(), model :: String.t()) :: map()
  def price_at_list_rates(usage, model) when is_map(usage) and is_binary(model),
    do: Pricing.price_at_list_rates(Streaming.json(usage), model)

  @doc """
  Refuses a request that asks a model for tools it cannot use or whose schemas
  its wire provider cannot accept.

  Public because it is a rule rather than plumbing, and worth testing without
  a network. Checked here rather than left to the provider because the failure
  is otherwise a `400` describing a field name, arriving after the request was
  paid for, on a session whose whole purpose was to run tools.

  A request with no tools passes whatever the model is: a chat-only model
  answering a chat-only session is not an error.

  The public form checks the model's own provider. Normal validation and run
  paths also account for a host's API-compatible transport route.
  """
  @spec check_tools(model :: term(), request :: Request.t()) ::
          :ok
          | {:error, {:tools_unsupported, String.t(), String.t()}}
          | {:error, {:tool_schema_unsupported, String.t(), String.t(), String.t(), String.t()}}
  def check_tools(model, %Request{} = request), do: check_tools(model, request, [])

  defp check_tools(_model, %Request{tools: []}, _options), do: :ok

  defp check_tools(model, %Request{tools: tools}, options) do
    with :ok <- check_tool_capability(model, tools) do
      check_tool_schemas(wire_provider(model, options), tools)
    end
  end

  defp check_tool_capability(model, tools) do
    if Connection.described?(model) == false or ReqLLM.ModelHelpers.tools_enabled?(model) do
      :ok
    else
      {:error,
       {:tools_unsupported, model.model,
        "#{model.model} does not support tool calling, and this session has " <>
          "#{length(tools)} tools to offer it. Choose a model that does, or run the session " <>
          "with no tools."}}
    end
  end

  defp check_tool_schemas("anthropic", tools) do
    Enum.reduce_while(tools, :ok, fn tool, :ok ->
      case forbidden_top_level_schema_keyword(Tool.schema(tool)) do
        nil ->
          {:cont, :ok}

        keyword ->
          name = Tool.name(tool)

          message =
            "Anthropic cannot accept tool #{inspect(name)} because its input schema uses " <>
              "top-level #{keyword}. Advertise a top-level object schema and enforce " <>
              "alternative argument shapes when the tool executes."

          {:halt, {:error, {:tool_schema_unsupported, "anthropic", name, keyword, message}}}
      end
    end)
  end

  defp check_tool_schemas(_provider, _tools), do: :ok

  defp forbidden_top_level_schema_keyword(schema) do
    Enum.find(@anthropic_forbidden_top_level_schema_keywords, &Map.has_key?(schema, &1))
  end

  defp wire_provider(%{provider: provider}, options) when is_atom(provider) do
    provider = Atom.to_string(provider)
    routes = Keyword.get(options, :transport_routes, %{})
    route = if is_map(routes), do: Map.get(routes, provider)
    routed_provider(route, provider)
  end

  defp wire_provider(_model, _options), do: nil

  defp routed_provider(route, default) when is_list(route) do
    case Keyword.get(route, :provider) do
      provider when is_binary(provider) -> provider
      provider when is_atom(provider) -> Atom.to_string(provider)
      _invalid -> default
    end
  end

  defp routed_provider(_route, default), do: default

  # `req_llm` ships a model database, so the window is a lookup rather than a table
  # lemieux would have to keep current — which is the business the
  # no-provider-adapters decision keeps this library out of. An unknown model
  # answers `nil`, and the session says it is planning against a stated
  # fallback rather than presenting a guess as knowledge.
  #
  # A model served on a local or compatible backend can have a window set at
  # load time. Ask endpoints that publish that limit instead of using the
  # catalog's ceiling for the model.
  @impl Lemieux.Provider
  def context_window(%State{route: route}, spec) when not is_nil(route),
    do: Route.context_window(route, spec)

  def context_window(provider_state, spec) do
    state = Connection.normalize_state(provider_state)

    case Connection.model(spec, state.options) do
      {:ok, %{provider: :ollama} = model} -> daemon_window(state, model)
      {:ok, model} -> model_list_window(state, spec, model) || catalog_window(model.limits)
      _otherwise -> nil
    end
  rescue
    # The model database lives behind an application a low-level caller may
    # not have started yet, and an accounting number is not worth a crash.
    _error -> nil
  end

  defp model_list_window(state, spec, model) do
    provider = ModelSpec.provider(spec)
    route = get_in(state.options, [:transport_routes, provider])

    with true <-
           Map.get(state.discover_context_window, provider, model_list_default(provider, route)),
         {:ok, options} <- Connection.options_for_model(state, model),
         {:ok, base_url, key, model_id} when is_binary(base_url) <-
           model_list_endpoint(route, spec, model, options) do
      base_url
      |> ModelList.entries(key)
      |> ModelList.context_window(model_id)
    else
      _unavailable -> nil
    end
  end

  defp model_list_default("vllm", nil), do: true

  defp model_list_default(_provider, route) when is_list(route),
    do: route[:discover_context_window] == true

  defp model_list_default(_provider, _route), do: false

  defp model_list_endpoint(nil, _spec, model, options) do
    with {:ok, provider} <- ReqLLM.provider(model.provider),
         {:ok, key, _source} <- ReqLLM.Keys.get(model, options) do
      {:ok, ProviderOptions.effective_base_url(provider, model, options), key,
       Wire.wire_id(model)}
    end
  end

  defp model_list_endpoint(route, spec, model, options) when is_list(route) do
    with {:ok, key} <- Connection.route_api_key(model, route, options) do
      {:ok, Keyword.get(options, :base_url, route[:base_url]), key, ModelSpec.model_id(spec)}
    end
  end

  defp model_list_endpoint(_route, _spec, _model, _options), do: nil

  defp catalog_window(%{context: window}) when is_integer(window) and window > 0, do: window
  defp catalog_window(_limits), do: nil

  defp daemon_window(%State{ollama_window: true} = state, model) do
    options = Connection.endpoint_options(state, "ollama")

    if Wire.local_daemon?(options),
      do: OllamaWindow.window(Wire.daemon_url(model, options), Wire.wire_id(model))
  end

  defp daemon_window(_state, _model), do: nil

  @doc """
  Translates a request's transcript into the context `req_llm` will send.

  Public because it is the interesting half of this module and the half worth
  testing without a network: a resumed session is only "exactly where it left
  off" if this function says so.

  Entries that are not part of the conversation — an error, a cancellation —
  produce no message. They stay in the transcript because they are what
  happened; they are not sent because a model cannot act on them.

  Two more rules keep a replayed transcript acceptable to the provider:

    * **An abandoned attempt is not replayed as the last word.** When a request
      dies mid-answer the session keeps what arrived — an assistant entry, then
      the provider's `:error` — and a retry sends the conversation again. Sent,
      that fragment would end the request: a prefill Anthropic continues rather
      than answers (and rejects outright under extended thinking, or with
      trailing whitespace), and a final assistant message Mistral refuses. After
      a successful retry it would sit beside the answer that replaced it. So an
      assistant entry without tool calls is left out when it was an abandoned
      attempt — followed by a provider failure, or marked `"partial"` — and
      nothing a person said came after it. A fragment the person has since
      answered stays, like a cancelled turn's checkpoint: they may be replying
      to it.
    * **Claude is sent no unsigned thinking.** Anthropic rejects a thinking
      block without its signature, and signed thinking travels in
      `reasoning_details`, which req_llm turns back into blocks. Thinking
      *content* — a turn cut off mid-thought, or thinking another provider
      produced before a model switch — carries no signature, so for Claude
      targets it is dropped unless the turn's Anthropic details are signed.
      Other providers still receive it, as their own reasoning content.

  An assistant turn left with nothing but thinking, and no tool calls, is not
  sent at all: it says nothing the conversation needs, and a turn that is only
  thinking cannot carry the cache breakpoint a request's last message gets.
  """
  @spec context(request :: Request.t()) :: Context.t()
  def context(%Request{} = request), do: context(request, request.model)

  @doc """
  Translates a request for an explicit transport model.

  Reasoning retention still follows the logical model in the request. Tool
  error metadata follows the transport because API-compatible routes may
  switch wire formats without changing the model's capabilities.
  """
  @spec context(request :: Request.t(), target_model :: String.t() | LLMDB.Model.t()) ::
          Context.t()
  defdelegate context(request, target_model), to: History

  @doc """
  What `model` can be shown besides text, from the model catalog —
  `[:text, :image, :pdf]` — or `:unknown`.

  A session asks this before a tool attaches an image (see
  `Lemieux.Tool.Attachment`), which is why unknown is its own answer rather
  than a guess either way: an image sent to a model that cannot read it is a
  refusal on every later request that still carries it, and the catalog's
  silence about a model says nothing about its eyes. A routed model answers
  `:unknown`; the route, not this catalog, knows what serves it.
  """
  @impl Lemieux.Provider
  # `term()`, as in the `Lemieux.Provider` callbacks: the adapter's state is
  # private, and a public spec naming it would document a hidden module.
  @spec input_modalities(state :: term(), model :: String.t()) :: [atom()] | :unknown
  def input_modalities(%State{route: route}, _spec) when not is_nil(route), do: :unknown
  def input_modalities(_state, spec) when is_binary(spec), do: History.catalog_modalities(spec)

  defp effort_values(%{capabilities: capabilities} = model) when is_map(capabilities) do
    case get_in(capabilities, [:reasoning, :effort, :values]) do
      values when is_list(values) and values != [] -> clean_efforts(values)
      _missing -> extra_effort_values(model)
    end
  end

  defp effort_values(model), do: extra_effort_values(model)

  # Some catalog sources have not promoted their effort list into the canonical
  # capability map — OpenAI GPT-5 in llm_db 2026.7.5 says reasoning is enabled
  # there while `reasoning_options` carries the actual choices. Reading the generic
  # metadata keeps the rule capability-shaped rather than provider-name-shaped.
  defp extra_effort_values(%{extra: extra}) when is_map(extra) do
    options = Map.get(extra, "reasoning_options") || Map.get(extra, :reasoning_options) || []

    Enum.find_value(options, [], fn
      %{"type" => "effort", "values" => values} when is_list(values) -> clean_efforts(values)
      %{type: "effort", values: values} when is_list(values) -> clean_efforts(values)
      _other -> nil
    end)
  end

  defp extra_effort_values(_model), do: []

  defp clean_efforts(values),
    do: values |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()

  defp with_default_effort([]), do: []
  defp with_default_effort(values), do: Enum.uniq(["default" | values])

  @doc false
  @spec resolve_model(String.t(), keyword()) :: {:ok, LLMDB.Model.t()} | {:error, term()}
  defdelegate resolve_model(spec, options), to: Connection

  @doc false
  @spec api_key_preflight?(provider :: atom()) :: boolean()
  defdelegate api_key_preflight?(provider), to: Connection

  @doc """
  Refuses to report a stream that broke off as a finished answer.

  Two failures reach this adapter as success. An OpenAI-compatible server that
  fails mid-answer sends an error event inside its `200` stream, which ReqLLM
  turns into a response with finish reason `:error` — and, when some text had
  already arrived, `check_answered/2` would accept it. A Claude stream can
  also end without the `message_delta`/`message_stop` that marks a complete
  answer or a typed error. Either way the transcript would record a
  truncated answer as whole, and nothing would retry it.

  So both become a `Lemieux.Provider.Interrupted`, which
  `Lemieux.Provider.Error` classifies as `:server`, like a `5xx`. What did
  arrive is emitted first as a `{:message, payload}` marked `"partial"`, with
  any usage the provider reported: the fragment keeps the signatures of the
  thinking blocks that completed, which the deltas alone cannot, and the
  tokens were billed whether or not the answer finished.

  The missing-terminal rule applies only to Claude's wire format, where ReqLLM
  is known to emit the marker. Elsewhere its absence says nothing, and a
  provider that never sends one must not have every answer called broken.
  """
  @spec check_complete(
          result :: map(),
          stream :: %{
            required(:terminal?) => boolean(),
            required(:error) => String.t() | nil,
            optional(:code) => String.t() | nil
          },
          target :: ReqLLM.model_input(),
          emit :: Lemieux.Provider.emit()
        ) :: :ok | {:error, Interrupted.t()}
  defdelegate check_complete(result, stream, target, emit), to: Streaming

  @doc """
  Refuses to report a request that produced nothing as a completed turn.

  Found live against OpenAI, and it is the kind of failure worth a rule. A
  request that the provider refused — no credit on the account — came back
  through the streaming path as `{:ok, response}` with an empty stream, no
  usage and a finish reason of `:incomplete`. Nothing in the response says why:
  the same request made non-streaming reports a `429` and a sentence about
  billing, but the streamed one arrives looking like a model that chose to say
  nothing.

  Reported as a finish, that is a session that answers with a blank line and
  goes idle, and a person with no idea their account is empty. So a turn with
  **no content, no tool calls, and a finish reason that is not a normal stop**
  is an error instead.

  Deliberately narrow. A model that stops with `:stop` and says nothing is odd
  but not broken; a truncated answer has content, and keeps it.

  The failure is `{:unanswered, model, finish_reason}`, which
  `Lemieux.Provider.Error.category/1` files under `:server` when the finish is
  `:incomplete` or `:unknown`, so the session's bounded retry asks again. It
  was `:other` — the OpenAI case above is a refusal, and a refusal is not
  retried — until a gateway behind a CDN closed a `200` stream with nothing
  in it, once in an 89-task benchmark, and the attempt was recorded as the
  model failing. The response does not say which of the two happened. A
  refusal that repeats fails every retry with the same sentence, which still
  names credit, quota and request validity; a cut stream is answered on the
  next try. `:length` and `:content_filter` with nothing in them stay
  `:other`: the provider finished on purpose and said so.
  """
  @spec check_answered(result :: map(), model :: String.t()) ::
          :ok | {:error, {:unanswered, String.t(), term()}}
  defdelegate check_answered(result, model), to: Streaming

  @doc """
  Decodes the arguments exactly as the provider supplied them.

  Kept public because malformed calls are an observable provider-boundary
  contract and embedders need to test it without constructing a live stream.
  A non-object JSON value is invalid for a tool even though it is valid JSON.
  """
  @spec decode_arguments(arguments :: term()) :: {:ok, map()} | {:error, term()}
  defdelegate decode_arguments(arguments), to: Streaming

  # Provider errors stay typed. Formatting belongs at the subscriber or
  # transcript presentation boundary; retaining the struct here is what lets
  # the session honor retry-after and recognize a context-window overflow.
  defdelegate message(error), to: ProviderError
end
