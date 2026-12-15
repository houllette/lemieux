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

  alias Lemieux.Entry
  alias Lemieux.ModelSpec
  alias Lemieux.OpenTelemetry
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Provider.Interrupted
  alias Lemieux.Provider.Priority
  alias Lemieux.Provider.Route
  alias Lemieux.Providers.ModelList
  alias Lemieux.Providers.OllamaWindow
  alias Lemieux.Providers.ReqLLM.CodexObject
  alias Lemieux.Providers.ReqLLM.PriceBands
  alias Lemieux.Providers.ReqLLM.Pricing
  alias Lemieux.Providers.ReqLLM.PromptCache
  alias Lemieux.Providers.ReqLLM.ResponseMetadata
  alias Lemieux.Request
  alias Lemieux.Tool
  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Provider.Options, as: ProviderOptions
  alias ReqLLM.Provider.Reasoning
  alias ReqLLM.Providers.Ollama, as: OllamaProvider
  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.StreamResponse

  # How long a stream may go quiet before it is a failure, and how that is
  # measured. `req_llm`'s thirty-second transport timeout is right for a web
  # request and wrong for this: a reasoning model asked a long question sends
  # nothing until it has thought. Two minutes replaced it, and `gpt-6.1-sol`
  # at xhigh then sent nothing for two minutes on two Terminal-Bench tasks
  # that pass without the limit (#31). So the transport may stay quiet, and
  # the bound moves to semantic progress: `req_llm`'s stream idle timer
  # starts with the stream and resets on each chunk, so a request that never
  # answers still fails. This is the pair `lmx` already passed, which left
  # the evaluation runner and the judge measuring under a policy `lmx` had
  # rejected.
  @default_receive_timeout :infinity
  @default_stream_idle_timeout :timer.minutes(5)

  # The ceiling on one answer from a local model. The moduledoc says why
  # there has to be one and why only there; this size is a long file written
  # in a single tool call with room to think first.
  @local_max_tokens 16_384

  # How long a local model's stream may stay silent, which is first of all
  # how long it may read before its first token. Measured cold prefill ran at
  # about 100 tokens a second for a 27B model, so a 64,000-token
  # conversation read from nothing takes over ten minutes.
  @local_idle_timeout :timer.minutes(15)

  # The options `req_llm` would see if anything named them: it refuses an
  # option it does not know, so these are this adapter's and stop here.
  @adapter_options [
    :prompt_caching,
    :local_max_tokens,
    :local_idle_timeout,
    :ollama_window,
    :discover_context_window,
    :configured_models
  ]

  # Every name a request's generated-token limit goes by.
  @output_limits [:max_tokens, :max_completion_tokens, :max_output_tokens]

  @anthropic_forbidden_top_level_schema_keywords ~w(oneOf allOf anyOf)

  defmodule State do
    @moduledoc false

    # Provider options can contain credentials, authenticated gateway URLs and
    # headers. A provider lives inside Session state, which OTP may include in
    # a crash report, so none of it is safe to inspect.
    @derive {Inspect, only: []}
    defstruct options: [],
              prompt_caching: :auto,
              api_keys: nil,
              api_key_defaults: nil,
              api_key_provider: nil,
              base_urls: %{},
              route: nil,
              response_metadata: %{headers: [], model_header: nil},
              local_max_tokens: nil,
              local_idle_timeout: nil,
              ollama_window: true,
              discover_context_window: %{},
              configured_models: []

    @type t :: %__MODULE__{
            route: Route.t() | nil,
            response_metadata: map(),
            options: keyword(),
            prompt_caching: :auto | :provider_default | :off,
            api_keys: %{String.t() => String.t()} | nil,
            api_key_defaults: %{String.t() => String.t()} | nil,
            api_key_provider: String.t() | nil,
            base_urls: %{String.t() => String.t()},
            local_max_tokens: pos_integer() | nil,
            local_idle_timeout: pos_integer() | nil,
            ollama_window: boolean(),
            discover_context_window: %{optional(String.t()) => boolean()},
            configured_models: [String.t()]
          }
  end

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
      output limit. Defaults to #{@local_max_tokens}; `nil` sends none,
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
  def new(opts \\ []) when is_list(opts), do: {__MODULE__, build_state(opts)}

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
    state = normalize_state(provider_state)
    options = Keyword.merge(state.options, opts)
    discovered = Enum.uniq(discover_models(state, opts) ++ configured_models(state, options))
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
    state = normalize_state(provider_state)

    for id <- @standard_access_models,
        spec = "openai:" <> id,
        advertise_standard_access?(spec, state),
        into: %{},
        do: {spec, %{standard_access?: true}}
  end

  defp advertise_standard_access?(spec, state) do
    with {:ok, model} <- standard_access_model(spec, state.options),
         {:ok, options} <- options_for_model(state, model),
         :ok <- check_key(model, options) do
      true
    else
      _other -> false
    end
  end

  defp standard_access_model("openai:" <> id = spec, options)
       when id in @standard_access_models do
    with nil <- get_in(options, [:transport_routes, "openai"]),
         {:ok, %{id: ^id} = resolved} <- model(spec, options),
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
    state = normalize_state(provider_state)

    with {:ok, model} <- model(spec, state.options),
         {:ok, options} <- validated_connection(state, model, spec) do
      check_tools(model, Request.new(spec, tools: tools), options)
    end
  end

  defp validated_connection(state, model, spec) do
    with {:ok, options} <- options_for_model(state, model),
         :ok <- check_key(model, options),
         :ok <- check_route_key(model, options),
         :ok <- check_chat_transport(model, spec, options) do
      {:ok, options}
    end
  end

  defp check_chat_transport(model, spec, options) do
    # The route supplies the actual wire model. Ask ReqLLM to check the
    # execution contract only when the logical model will go on the wire.
    with nil <- get_in(options, [:transport_routes, ModelSpec.provider(spec)]),
         {:error, _reason} <-
           ReqLLM.ProviderDispatch.get(model, :chat, Keyword.put(options, :stream, true)) do
      {:error, {:unknown_model, spec, :unsupported_chat_transport}}
    else
      _available -> :ok
    end
  end

  @impl Lemieux.Provider
  def reasoning_efforts(%State{route: route}, spec) when not is_nil(route),
    do: route |> Route.reasoning_efforts(spec) |> with_default_effort()

  def reasoning_efforts(state, spec) do
    options = normalize_state(state).options

    case model(spec) do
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
    state = normalize_state(provider_state)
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
      stream_at(
        request,
        target,
        put_tools(options |> Priority.clear() |> request_options(), request.tools),
        emit,
        state,
        nil
      )
    end
  end

  defp run_request(state, request, emit) do
    with {:ok, model} <- model(request.model, state.options),
         {:ok, options} <- options_for_model(state, model),
         :ok <- check_key(model, options),
         :ok <- check_route_key(model, options),
         :ok <- check_tools(model, request, options) do
      stream(request, model, options, emit, state)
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
    case normalize_state(state) do
      %State{route: nil} = direct ->
        options = endpoint_options(direct, ModelSpec.provider(spec))

        if fast_transport?(options, spec),
          do: Enum.filter(["fast", "ultrafast"], &(not is_nil(fast_tier(spec, &1)))),
          else: []

      %State{route: route} ->
        Route.fast_modes(route, spec)
    end
  end

  @impl Lemieux.Provider
  def priority_tiers(state, spec) do
    case normalize_state(state) do
      %State{route: nil} = direct ->
        options = endpoint_options(direct, ModelSpec.provider(spec))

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
         {:ok, %{provider: provider, extra: extra}} <- model(spec),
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
    with {:ok, %{provider: provider, extra: extra}} <- model(spec),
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
    request_target(spec, endpoint_options(state, ModelSpec.provider(spec)))
  end

  def request_target(spec, options) when is_binary(spec) and is_list(options) do
    routes = Keyword.get(options, :transport_routes, %{})

    with {:ok, {provider, model_id}} <- ModelSpec.split(spec),
         {:ok, options} <- reasoning_mode(spec, options),
         {:ok, options} <- standard_access_options(spec, options),
         {:ok, options} <- priority_options(options, spec) do
      request_target(spec, model_id, Map.get(routes, provider), request_options(options))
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
        with {:ok, model} <- model(spec), do: persistent_options(model, spec, options)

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
         {:ok, logical_model} <- routed_model(spec, model_id, route),
         {:ok, key} <- route_api_key(logical_model, route, options),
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
    with %State{route: nil} = state <- normalize_state(provider_state),
         provider when provider in ["openai", "google"] <- ModelSpec.provider(spec),
         options = endpoint_options(state, provider),
         true <- standard_prices?(options, spec) and standard_prices?(params, spec),
         {:ok, model} <- model(spec, options),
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
    state = normalize_state(state)

    options = endpoint_options(state, ModelSpec.provider(request.model))

    case model(request.model, Keyword.merge(options, request.params)) do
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

  # `req_llm` prices the usage it reports from the same tariff and leaves the
  # cost out (`pricing.status` `"unknown"`) when it cannot resolve it. A direct
  # request's usage goes through `price_at_list_rates/2` on its way out, for
  # the reason the estimate does: a session that cannot price what it just
  # spent has unknown spend, and the gate stops it before the next request.
  # Every routed request is left exactly as reported; a gateway owns its own
  # tariff.
  defp price_usage(emit, request, nil, policy, model, options) do
    fn
      {:usage, usage} ->
        accounted =
          usage
          |> account_usage(request.model)
          |> Pricing.cache_savings(model, options)
          |> Map.put("prompt_cache", PromptCache.receipt(policy, request))

        emit.({:usage, accounted})

      event ->
        emit.(event)
    end
  end

  defp price_usage(emit, _request, _route, _policy, _model, _options), do: emit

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
  def account_usage(usage, model), do: Pricing.account_usage(json(usage), model)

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
    do: Pricing.price_at_list_rates(json(usage), model)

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
    if described?(model) == false or ReqLLM.ModelHelpers.tools_enabled?(model) do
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
    state = normalize_state(provider_state)

    case model(spec, state.options) do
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
         {:ok, options} <- options_for_model(state, model),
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
      {:ok, ProviderOptions.effective_base_url(provider, model, options), key, wire_id(model)}
    end
  end

  defp model_list_endpoint(route, spec, model, options) when is_list(route) do
    with {:ok, key} <- route_api_key(model, route, options) do
      {:ok, Keyword.get(options, :base_url, route[:base_url]), key, ModelSpec.model_id(spec)}
    end
  end

  defp model_list_endpoint(_route, _spec, _model, _options), do: nil

  defp catalog_window(%{context: window}) when is_integer(window) and window > 0, do: window
  defp catalog_window(_limits), do: nil

  defp daemon_window(%State{ollama_window: true} = state, model) do
    options = endpoint_options(state, "ollama")
    if local_daemon?(options), do: OllamaWindow.window(daemon_url(model, options), wire_id(model))
  end

  defp daemon_window(_state, _model), do: nil

  # A host may route the `ollama` provider through another wire, in which
  # case what answers is not the daemon this module knows how to ask.
  defp local_daemon?(options) do
    case Keyword.get(options, :transport_routes) do
      routes when is_map(routes) -> not Map.has_key?(routes, "ollama")
      _none -> true
    end
  end

  defp daemon_url(model, options),
    do: ProviderOptions.effective_base_url(OllamaProvider, model, options)

  defp wire_id(model), do: model.provider_model_id || model.id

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
  def context(%Request{} = request, %{provider: provider, id: id}),
    do: context(request, ModelSpec.join(Atom.to_string(provider), id))

  def context(%Request{} = request, target_model) when is_binary(target_model) do
    system = if request.system, do: [Context.system(request.system)], else: []
    thinking = thinking_policy(request.model, target_model)

    policy = %{
      mode: media_mode(target_model),
      accepts: catalog_modalities(target_model),
      replay: if(request.model == target_model and persistent?(request.params), do: target_model)
    }

    messages =
      request.entries
      |> without_abandoned_attempts()
      |> Enum.flat_map(&messages(&1, thinking, policy))
      |> settle_follow_ups()
      |> tool_error_metadata(target_model)

    Context.new(system ++ messages)
  end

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
  def input_modalities(_state, spec) when is_binary(spec), do: catalog_modalities(spec)

  defp catalog_modalities(spec) do
    case model(spec) do
      {:ok, %{modalities: %{input: [_ | _] = input}}} -> input
      _unknown -> :unknown
    end
  rescue
    # The catalog lives behind an application a low-level caller may not have
    # started; not knowing is the honest answer then too.
    _error -> :unknown
  end

  # Where an image or a document from a tool result goes. Claude, Gemini and
  # Bedrock's Converse take them inside the tool result itself, which is where
  # the model looks for what its call returned. OpenAI-compatible chat wires
  # accept images only in a user message — a tool message carrying one is
  # refused — so for every other wire they follow the run of tool results in
  # one user message, the standard workaround, labelled with the call they
  # came from.
  defp media_mode(target_model) do
    cond do
      claude_wire?(target_model) -> :nest
      wire_provider(target_model) in ~w(google google_vertex amazon_bedrock) -> :nest
      true -> :follow
    end
  end

  # Collects each run of tool messages' follow-up attachments into one user
  # message after the run. Tool results must answer the assistant's calls
  # immediately and together, so nothing may come between them.
  defp settle_follow_ups(items), do: settle(items, [], [])

  defp settle([], settled, pending), do: Enum.reverse(follow_up(pending, settled))

  defp settle([{:follow_up, parts} | rest], settled, pending),
    do: settle(rest, settled, pending ++ parts)

  defp settle([%Message{role: :tool} = message | rest], settled, pending),
    do: settle(rest, [message | settled], pending)

  defp settle([message | rest], settled, pending),
    do: settle(rest, [message | follow_up(pending, settled)], [])

  defp follow_up([], settled), do: settled
  defp follow_up(parts, settled), do: [Context.user(parts) | settled]

  # What happens to an assistant turn's thinking content: `:drop` for a model
  # that does not think, `:signed` for a Claude wire (kept only beside signed
  # Anthropic details), `:keep` otherwise. Reasoning follows the logical model;
  # signatures follow the wire, which is what validates them.
  defp thinking_policy(model, target_model) do
    cond do
      not thinks?(model) -> :drop
      claude_wire?(target_model) -> :signed
      true -> :keep
    end
  end

  defp without_abandoned_attempts(entries) do
    {kept, _state} =
      entries
      |> Enum.reverse()
      |> Enum.reduce({[], %{next: :end, failed?: false}}, &abandoned/2)

    kept
  end

  # Read from the end, so each entry knows what follows it: the next
  # conversation entry (`:end` when there is none) and whether a provider
  # failure lies in between. A dropped attempt leaves `next` as it was — what
  # follows it follows the attempt before it too.
  defp abandoned(%Entry{type: :assistant} = entry, {kept, state}) do
    if abandoned_attempt?(entry, state),
      do: {kept, %{state | failed?: false}},
      else: {[entry | kept], %{next: :assistant, failed?: false}}
  end

  defp abandoned(%Entry{type: type} = entry, {kept, _state}) when type in [:user, :tool_result],
    do: {[entry | kept], %{next: type, failed?: false}}

  # A provider failure writes its category beside its reason. A budget or loop
  # stop writes an `:error` too, but ends work rather than abandoning an answer.
  defp abandoned(
         %Entry{type: :error, payload: %{"category" => _category}} = entry,
         {kept, state}
       ),
       do: {[entry | kept], %{state | failed?: true}}

  defp abandoned(entry, {kept, state}), do: {[entry | kept], state}

  defp abandoned_attempt?(%Entry{payload: payload}, %{next: next, failed?: failed?}) do
    next in [:end, :assistant] and not match?(%{"tool_calls" => [_ | _]}, payload) and
      (failed? or match?(%{"partial" => true}, payload))
  end

  defp tool_error_metadata(messages, target_model) do
    # req_llm consumes `:is_error` for Anthropic and its cloud hosts, while its
    # OpenAI-style encoder copies metadata verbatim onto the wire. ZAI rejects that
    # field with HTTP 400 after every denied or failed tool, so only transports that
    # consume the annotation receive it. The textual failure and the durable
    # transcript status remain available everywhere.
    if claude_wire?(target_model) or
         ModelSpec.provider(target_model) in ~w(amazon_bedrock google_vertex) do
      messages
    else
      Enum.map(messages, fn
        %Message{role: :tool} = message ->
          %{message | metadata: Map.delete(message.metadata, :is_error)}

        message ->
          message
      end)
    end
  end

  # A transcript outlives the model that produced it: `lmx --resume ID --model
  # openai:gpt-4o-mini` replays a conversation Claude thought its way through. The
  # thinking stays in the transcript because it happened, and is not sent to a
  # model that has no concept of it. Unknown models keep everything — absent
  # capability data is not evidence of an absent capability, and sending too much
  # is a clear provider error while sending too little is a confident wrong answer.
  defp thinks?(spec) do
    case model(spec) do
      {:ok, model} -> described?(model) == false or ReqLLM.ModelHelpers.reasoning_enabled?(model)
      _otherwise -> true
    end
  rescue
    _error -> true
  end

  # Whether the model database has anything to say about this model at all. Every
  # locally-served model answers no: Ollama resolves `ollama:qwen3.8:27b-mxfp8`
  # happily and reports `capabilities: nil`, because nobody published a datasheet
  # for last night's quantisation. Reading that absence as "cannot use tools, does
  # not think" makes every local model useless through checks meant to help, so the
  # capability checks act only on data that exists.
  defp described?(%{capabilities: capabilities}) when is_map(capabilities),
    do: map_size(capabilities) > 0

  defp described?(_model), do: false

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

  defp messages(entry, thinking, media)

  # An attachment-bearing turn is one user message with several content parts, and
  # `req_llm` turns each into whatever the selected provider calls it. Doing that
  # translation here would be the hand-rolled provider adapter this module exists
  # not to be. Matched above the plain clause on purpose: `%{"text" => text}` is a
  # subset match and would shadow this one, dropping every attachment silently.
  defp messages(
         %Entry{type: :user, payload: %{"text" => text, "attachments" => [_ | _] = attachments}},
         _thinking,
         media
       ),
       do: [
         Context.user([
           ContentPart.text(text) | Enum.flat_map(attachments, &attachment(&1, media))
         ])
       ]

  defp messages(%Entry{type: :user, payload: %{"text" => text}}, _thinking, _media),
    do: [Context.user(text)]

  defp messages(%Entry{type: :system, payload: %{"text" => text}}, _thinking, _media),
    do: [Context.system(text)]

  defp messages(
         %Entry{type: :assistant, payload: %{"content" => parts} = payload},
         thinking,
         policy
       ) do
    # The reasoning details have to come along for a model that thinks: they
    # are what the next request replays, and a provider that receives an
    # assistant turn whose thinking has gone missing rejects the whole
    # conversation.
    assistant(sendable_thinking(parts, payload, thinking), payload, thinking != :drop)
    |> restore_replay(payload, policy.replay)
  end

  defp messages(%Entry{type: :tool_result, payload: payload}, _thinking, media) do
    # Anthropic has a first-class `is_error` bit on tool results. Dropping the
    # transcript's error status here made a failed call indistinguishable from
    # a successful one after resume, and made a blank failure look exactly like
    # an empty success even in the request immediately following the call.
    metadata = if payload["error"] == true, do: %{is_error: true}, else: %{}

    # An attachment this model cannot take comes back as a sentence saying so,
    # which belongs with the result's text rather than in a message of its own.
    {notes, parts} =
      payload
      |> Map.get("attachments", [])
      |> Enum.flat_map(&attachment(&1, media))
      |> Enum.split_with(&(&1.type == :text))

    output = Enum.join([tool_result_output(payload) | Enum.map(notes, & &1.text)], "\n")

    tool_result(payload, output, metadata, parts, media.mode)
  end

  defp messages(%Entry{}, _thinking, _media), do: []

  defp tool_result(payload, output, metadata, [], _mode),
    do: [Context.tool_result_message(payload["name"], payload["call_id"], output, metadata)]

  defp tool_result(payload, output, metadata, parts, :nest) do
    content = [ContentPart.text(output) | parts]
    [Context.tool_result_message(payload["name"], payload["call_id"], content, metadata)]
  end

  defp tool_result(payload, output, metadata, parts, :follow) do
    label =
      ContentPart.text("[attached by the #{payload["name"]} call above (#{payload["call_id"]})]")

    [
      Context.tool_result_message(payload["name"], payload["call_id"], output, metadata),
      {:follow_up, [label | parts]}
    ]
  end

  defp sendable_thinking(parts, _payload, :keep), do: parts
  defp sendable_thinking(parts, _payload, :drop), do: Enum.reject(parts, &thinking_part?/1)

  defp sendable_thinking(parts, payload, :signed) do
    if signed_anthropic_thinking?(payload),
      do: parts,
      else: Enum.reject(parts, &thinking_part?/1)
  end

  defp thinking_part?(part), do: part["type"] == "thinking"

  # What req_llm's Anthropic encoder will turn into thinking blocks: a detail
  # from Anthropic carrying its signature, or its redacted form. Details from
  # any other provider are skipped by that encoder, which then falls back to
  # the thinking content — unsigned, and refused.
  defp signed_anthropic_thinking?(%{"reasoning_details" => details}) when is_list(details) do
    Enum.any?(details, fn detail ->
      is_map(detail) and detail["provider"] in ["anthropic", :anthropic] and
        (signed?(detail["signature"]) or redacted?(detail))
    end)
  end

  defp signed_anthropic_thinking?(_payload), do: false

  defp signed?(signature), do: is_binary(signature) and signature != ""

  defp redacted?(%{"encrypted?" => true, "provider_data" => %{"data" => data}}),
    do: is_binary(data) and data != ""

  defp redacted?(_detail), do: false

  defp tool_result_output(%{"error" => true} = payload) do
    case payload["output"] do
      output when is_binary(output) ->
        if String.trim(output) == "",
          do: "[tool failed without an error message]",
          else: output

      _missing ->
        "[tool failed without an error message]"
    end
  end

  defp tool_result_output(payload), do: payload["output"]

  # An assistant turn stripped down to nothing is dropped rather than sent
  # empty: providers reject a contentless assistant message as readily as they
  # reject thinking they do not understand, and a turn that was only thinking
  # said nothing the conversation needs — nor can it be a request's last
  # message, whose final block carries Anthropic's cache breakpoint and a
  # thinking block may not.
  defp assistant(parts, payload, thinks?) do
    calls = tool_calls(payload)

    cond do
      is_nil(calls) and Enum.all?(parts, &thinking_part?/1) ->
        []

      parts == [] ->
        [Context.assistant([], tool_calls: calls)]

      true ->
        message = Context.assistant(Enum.map(parts, &content_part/1), tool_calls: calls)
        [%{message | reasoning_details: if(thinks?, do: reasoning_details(payload))}]
    end
  end

  # The ordered output includes hosted clock events and encrypted reasoning.
  # Reconstructing it from rendered text and local calls loses both. Restore
  # only for the same model in persistent mode, including tool-only messages.
  defp restore_replay(
         [message],
         %{"responses_replay" => %{"model" => model, "items" => items}},
         "openai:" <> _ = model
       )
       when is_list(items) do
    replay = %{provider: :openai, items: items}
    [%{message | metadata: Map.put(message.metadata, :responses_replay, replay)}]
  end

  defp restore_replay(messages, _payload, _model), do: messages

  defp tool_calls(%{"tool_calls" => calls}) when is_list(calls) do
    Enum.map(calls, &{&1["name"], &1["arguments"] || %{}, [id: &1["id"]]})
  end

  defp tool_calls(_payload), do: nil

  # An attachment whose shape this build does not recognise is dropped rather than
  # sent. Transcripts are forward-compatible within a schema version, so a newer
  # lemieux may have written a kind this one has no part type for, and a message
  # assembled out of `nil` is a provider 400 on a turn whose text was fine.
  # An image for a model the catalog says cannot view images is a refusal of the
  # whole request, and of every later one, since the transcript keeps it: a
  # `/model` switch from Claude to a text-only model would otherwise end the
  # session. So it is described instead. Only a known absence counts — a model
  # the catalog has no data for keeps receiving what the person attached, as it
  # always did. Documents are left alone: the catalog is patchier about PDFs
  # than images, and one wrongly withheld is a file the person asked about.
  defp attachment(%{"kind" => "image"} = attachment, %{accepts: [_ | _] = accepts}) do
    if :image in accepts,
      do: attachment(attachment),
      else: [ContentPart.text(unsent(attachment))]
  end

  defp attachment(attachment, _media), do: attachment(attachment)

  defp unsent(%{"path" => path}) when is_binary(path) and path != "",
    do: "[the image #{path} is not shown: the current model cannot view images]"

  defp unsent(_attachment), do: "[an image is not shown: the current model cannot view images]"

  defp attachment(%{"kind" => "image", "data" => data, "media_type" => media_type}),
    do: decoded(data, &ContentPart.image(&1, media_type))

  defp attachment(%{"kind" => "document", "data" => data} = binary),
    do: decoded(data, &ContentPart.file(&1, file_name(binary), binary["media_type"]))

  defp attachment(%{"text" => text}) when is_binary(text), do: [ContentPart.text(text)]
  defp attachment(_unknown), do: []

  # A provider that takes a document by name (OpenAI's `input_file`) wants one;
  # an MCP server's embedded resource may not have given it any.
  defp file_name(%{"path" => path}) when is_binary(path) and path != "", do: Path.basename(path)
  defp file_name(%{"media_type" => "application/pdf"}), do: "document.pdf"
  defp file_name(_binary), do: "document"

  # Base64 in the transcript, raw in the content part: every provider encoder
  # in `req_llm` calls `Base.encode64/1` on `:data` itself, so handing it
  # already-encoded bytes would send a base64 of a base64. A blob that will
  # not decode is dropped for the same reason an unknown kind is.
  defp decoded(data, build) when is_binary(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> [build.(bytes)]
      :error -> []
    end
  end

  defp decoded(_data, _build), do: []

  defp content_part(%{"type" => "text", "text" => text}), do: ContentPart.text(text)
  defp content_part(%{"type" => "thinking", "text" => text}), do: ContentPart.thinking(text)

  defp reasoning_details(%{"reasoning_details" => details}) when is_list(details) do
    Enum.map(details, fn detail ->
      %ReasoningDetails{
        text: detail["text"],
        signature: detail["signature"],
        encrypted?: detail["encrypted?"] == true,
        provider: provider_atom(detail["provider"]),
        format: detail["format"],
        index: detail["index"] || 0,
        provider_data: detail["provider_data"] || %{}
      }
    end)
  end

  defp reasoning_details(_payload), do: nil

  # Provider names are `req_llm`'s own atoms, so they already exist by the
  # time a transcript is read back. A name this build has never heard of
  # becomes nil rather than a new atom minted from a file.
  defp provider_atom(nil), do: nil
  defp provider_atom(name) when is_atom(name), do: name

  defp provider_atom(name) when is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  @doc false
  @spec resolve_model(String.t(), keyword()) :: {:ok, LLMDB.Model.t()} | {:error, term()}
  def resolve_model(spec, options) do
    routes = Keyword.get(options, :transport_routes, %{})
    route = Map.get(routes, ModelSpec.provider(spec), [])
    routed_model(spec, ModelSpec.model_id(spec), route)
  end

  defp routed_model(spec, model_id, route) when is_binary(model_id) and is_list(route) do
    case Keyword.get(route, :model_provider) do
      nil -> ReqLLM.model(spec)
      provider -> ReqLLM.model(%{provider: provider, id: model_id})
    end
  end

  defp routed_model(spec, _model_id, _route), do: ReqLLM.model(spec)

  defp model(spec, options \\ []) do
    case resolve_model(spec, options) do
      {:ok, model} -> {:ok, model}
      {:error, error} -> {:error, {:unknown_model, spec, error}}
    end
  end

  defp build_state(opts) do
    route = route!(opts)

    if Keyword.has_key?(opts, :api_keys) and Keyword.has_key?(opts, :api_key) do
      raise ArgumentError, ":api_keys and :api_key are mutually exclusive"
    end

    if Keyword.has_key?(opts, :api_key_provider) and not Keyword.has_key?(opts, :api_key) do
      raise ArgumentError, ":api_key_provider requires :api_key"
    end

    %State{
      route: route,
      prompt_caching: PromptCache.mode!(Keyword.get(opts, :prompt_caching, :auto)),
      response_metadata: ResponseMetadata.options!(Keyword.get(opts, :response_metadata, [])),
      options:
        opts
        |> Keyword.drop([
          :api_keys,
          :api_key_defaults,
          :api_key_provider,
          :base_urls,
          :route,
          :response_metadata
          | @adapter_options
        ])
        |> default_timeouts(),
      base_urls: Keyword.get(opts, :base_urls, %{}),
      api_key_defaults: normalize_api_keys(Keyword.get(opts, :api_key_defaults)),
      api_keys: normalize_api_keys(Keyword.get(opts, :api_keys)),
      api_key_provider: normalize_provider_name(Keyword.get(opts, :api_key_provider)),
      local_max_tokens: optional_positive(opts, :local_max_tokens, @local_max_tokens),
      local_idle_timeout: optional_positive(opts, :local_idle_timeout, @local_idle_timeout),
      ollama_window: Keyword.get(opts, :ollama_window, true) == true,
      discover_context_window: Keyword.get(opts, :discover_context_window, %{}),
      configured_models: Keyword.get(opts, :configured_models, [])
    }
  end

  defp optional_positive(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_nil(value) or (is_integer(value) and value > 0) ->
        value

      invalid ->
        raise ArgumentError,
              "#{inspect(key)} must be a positive integer or nil, got: #{inspect(invalid)}"
    end
  end

  @direct_only [
    :base_url,
    :base_urls,
    :api_key,
    :api_keys,
    :api_key_defaults,
    :api_key_provider,
    :transport_routes,
    :discover_context_window,
    :configured_models
  ]

  # Unknown options are forwarded to req_llm on every request, so an `:ixway`
  # that was quietly forwarded would build a direct provider with no key and the
  # gateway settings lost. Refused by name, pointing at the replacement.
  defp route!(opts) do
    if Keyword.has_key?(opts, :ixway) do
      raise ArgumentError,
            ":ixway is not an option of #{inspect(__MODULE__)}.new/1. Build a gateway-routed " <>
              "provider with Lemieux.Ixway.provider/2, or pass route: {module, state} for any " <>
              "Lemieux.Provider.Route"
    end

    case Keyword.get(opts, :route) do
      nil ->
        nil

      {module, _state} = route when is_atom(module) ->
        if Enum.any?(@direct_only, &Keyword.has_key?(opts, &1)) do
          raise ArgumentError,
                ":route cannot be combined with direct-provider routing or credentials"
        end

        route

      other ->
        raise ArgumentError,
              ":route must be a {module, state} pair implementing Lemieux.Provider.Route, got: " <>
                inspect(other)
    end
  end

  defp normalize_state(%State{} = state), do: state

  # The callback module and its keyword state predate State. Keep accepting the
  # old shape because host provider wrappers delegate directly to these
  # callbacks as well as constructing providers through new/1.
  defp normalize_state(opts) when is_list(opts), do: build_state(opts)

  defp normalize_api_keys(nil), do: nil

  defp normalize_api_keys(keys) when is_map(keys) do
    Enum.reduce(keys, %{}, fn
      {provider, key}, normalized when is_binary(key) and key != "" ->
        Map.put(normalized, normalize_provider_name(provider), key)

      {_provider, key}, normalized when key in [nil, ""] ->
        normalized

      {provider, _key}, _normalized ->
        raise ArgumentError, "API key for #{inspect(provider)} must be a string"
    end)
  end

  defp normalize_api_keys(_other), do: raise(ArgumentError, ":api_keys must be a map")

  defp normalize_provider_name(nil), do: nil
  defp normalize_provider_name(provider) when is_atom(provider), do: Atom.to_string(provider)

  defp normalize_provider_name(provider) when is_binary(provider) do
    case provider |> String.trim() |> String.downcase() do
      "" -> raise ArgumentError, "provider name cannot be empty"
      normalized -> normalized
    end
  end

  defp normalize_provider_name(provider) do
    raise ArgumentError, "provider name must be an atom or string, got: #{inspect(provider)}"
  end

  defp discover_models(%State{api_keys: keys} = state, opts) when is_map(keys) do
    query_opts = Keyword.merge(state.options, opts)

    keys
    |> Enum.sort()
    |> Enum.flat_map(fn {provider, key} ->
      if requested_provider?(query_opts, provider) do
        discover_provider(state, opts, provider, api_key: key)
      else
        []
      end
    end)
    |> Enum.uniq()
  end

  defp discover_models(%State{api_key_provider: provider} = state, opts)
       when is_binary(provider) do
    query_opts = Keyword.merge(state.options, opts)

    if requested_provider?(query_opts, provider),
      do: discover_provider(state, opts, provider),
      else: []
  end

  defp discover_models(%State{options: options} = state, opts) do
    if Keyword.has_key?(options, :api_key) do
      case Keyword.get(Keyword.merge(options, opts), :scope) do
        provider when is_atom(provider) and provider != :all ->
          discover_provider(state, opts, Atom.to_string(provider))

        # A scalar key carries no provider identity. Treating it as an
        # all-provider credential is what produced the enormous, unusable
        # picker; require a scoped query while old callers migrate.
        _unscoped ->
          []
      end
    else
      options = Keyword.merge(state.options, opts)
      ordinary = options |> request_options() |> ReqLLM.available_models()

      Enum.uniq(ordinary ++ discover_routed_models(options) ++ discover_default_keys(state, opts))
    end
  end

  defp configured_models(state, options) do
    Enum.filter(state.configured_models, fn spec ->
      provider = ModelSpec.provider(spec)

      with true <- requested_provider?(options, provider),
           true <- configured_scope?(state, provider, options),
           {:ok, model} <- configured_model(spec, state.options),
           true <- configured_requirements?(model, options),
           {:ok, _options} <- validated_connection(state, model, spec) do
        true
      else
        _unavailable -> false
      end
    end)
  end

  defp configured_scope?(%State{api_keys: keys}, provider, _options) when is_map(keys),
    do: Map.has_key?(keys, provider)

  defp configured_scope?(%State{api_key_provider: provider}, name, _options)
       when is_binary(provider),
       do: provider == name

  defp configured_scope?(state, _provider, options),
    do:
      not Keyword.has_key?(state.options, :api_key) or Keyword.get(options, :scope, :all) != :all

  defp configured_model(spec, options) do
    # Configured IDs on self-hosted providers may lack a catalog entry. Use
    # an inline model for discovery so opening menus does not warn repeatedly.
    with {:ok, {provider, id}} <- ModelSpec.split(spec),
         nil <- get_in(options, [:transport_routes, provider]),
         atom when not is_nil(atom) <- provider_atom(provider),
         {:ok, _module} <- ReqLLM.provider(atom),
         {:error, :not_found} <- LLMDB.Catalog.model(atom, id) do
      ReqLLM.model(%{provider: atom, id: id})
    else
      _other -> model(spec, options)
    end
  end

  defp configured_requirements?(model, options) do
    filters = Keyword.take(options, [:require, :forbid])

    if described?(model) do
      {model.provider, model.id} in LLMDB.Query.candidates([scope: model.provider] ++ filters)
    else
      capabilities = [chat: true, tools: true]

      Enum.all?(filters[:require] || [], &(&1 in capabilities)) and
        Enum.all?(filters[:forbid] || [], &(&1 not in capabilities))
    end
  end

  defp discover_default_keys(%State{api_key_defaults: nil}, _opts), do: []

  defp discover_default_keys(state, opts) do
    Enum.flat_map(state.api_key_defaults, fn {provider, _key} ->
      with true <- requested_provider?(opts, provider),
           atom when not is_nil(atom) <- provider_atom(provider),
           {:ok, options} <- default_key_options(state.options, state.api_key_defaults, atom),
           {:ok, key, _source} <- ReqLLM.Keys.get(atom, options) do
        discover_provider(state, opts, provider, api_key: key)
      else
        _unavailable -> []
      end
    end)
  end

  defp discover_routed_models(options) do
    options
    |> Keyword.get(:transport_routes, %{})
    |> Enum.sort()
    |> Enum.flat_map(fn {provider, route} ->
      discover_routed_provider(options, provider, route)
    end)
  end

  defp discover_routed_provider(options, provider, route) when is_list(route) do
    with true <- requested_provider?(options, provider),
         provider_atom when is_atom(provider_atom) <- provider_atom(provider),
         {:ok, key} <- route_api_key(provider_atom, route, options) do
      options
      |> request_options()
      |> Keyword.put(:scope, provider_atom)
      |> Keyword.put(:api_key, key)
      |> ReqLLM.available_models()
    else
      _unavailable -> []
    end
  end

  defp discover_routed_provider(_options, _provider, _route), do: []

  defp discover_provider(state, opts, provider, extra \\ []) do
    case provider_atom(provider) do
      nil ->
        []

      provider_atom ->
        state
        |> endpoint_options(provider)
        |> Keyword.merge(opts)
        |> Keyword.merge(extra)
        |> Keyword.put(:scope, provider_atom)
        |> request_options()
        |> ReqLLM.available_models()
    end
  end

  defp requested_provider?(opts, provider) do
    case Keyword.get(opts, :scope, :all) do
      :all -> true
      requested when is_atom(requested) -> Atom.to_string(requested) == provider
      requested when is_binary(requested) -> String.downcase(requested) == provider
      _invalid -> false
    end
  end

  defp endpoint_options(%State{options: options, base_urls: urls}, provider) do
    case Map.fetch(urls, provider) do
      {:ok, url} -> Keyword.put_new(options, :base_url, url)
      :error -> options
    end
  end

  defp options_for_model(state, model) do
    with {:ok, options} <- credential_options(state, model) do
      {:ok, endpoint_options(%{state | options: options}, Atom.to_string(model.provider))}
    end
  end

  defp credential_options(%State{api_keys: keys} = state, model) when is_map(keys) do
    provider = Atom.to_string(model.provider)

    case Map.fetch(keys, provider) do
      {:ok, key} ->
        {:ok, Keyword.put(state.options, :api_key, key)}

      :error ->
        missing_scoped_key(state.options, model, ":api_keys has no #{provider} entry")
    end
  end

  defp credential_options(%State{api_key_provider: provider} = state, model)
       when is_binary(provider) do
    if Atom.to_string(model.provider) == provider do
      {:ok, state.options}
    else
      missing_scoped_key(
        state.options,
        model,
        "the scalar :api_key belongs to #{provider}, not #{model.provider}"
      )
    end
  end

  defp credential_options(%State{api_key_defaults: %{"vllm" => _} = defaults} = state, %{
         provider: :vllm
       }) do
    default_key_options(state.options, defaults, :vllm)
  end

  defp credential_options(%State{api_key_defaults: defaults} = state, model)
       when is_map(defaults) do
    case ReqLLM.Keys.get(model, state.options) do
      {:ok, _key, _source} ->
        {:ok, state.options}

      {:error, _} ->
        default_key_options(state.options, defaults, model.provider)
    end
  end

  defp credential_options(%State{} = state, _model), do: {:ok, state.options}

  # vLLM borrows OPENAI_API_KEY as a fallback. A saved key belongs to the
  # configured vLLM endpoint, where the person's OpenAI credential must
  # not be sent in its place.
  defp default_key_options(options, %{"vllm" => saved}, :vllm) do
    key = Application.get_env(:req_llm, :vllm_api_key) || saved
    {:ok, Keyword.put_new(options, :api_key, key)}
  end

  defp default_key_options(options, defaults, provider) do
    # An explicitly empty ambient credential disables access; it must not
    # silently revive a saved key. Only absence permits a personal fallback.
    ambient =
      System.get_env(ReqLLM.Keys.env_var_name(provider)) ||
        Application.get_env(:req_llm, ReqLLM.Keys.config_key(provider))

    key = if is_nil(ambient), do: Map.get(defaults, Atom.to_string(provider))
    {:ok, if(key, do: Keyword.put(options, :api_key, key), else: options)}
  end

  defp missing_scoped_key(options, model, hint) do
    route = get_in(options, [:transport_routes, Atom.to_string(model.provider)])

    if provider_has_key_setting?(model.provider) or
         (is_list(route) and not Keyword.has_key?(route, :default_api_key)) do
      {:error, {:missing_api_key, model.provider, hint}}
    else
      # Local and other credential-free providers remain usable alongside a
      # map of remote credentials.
      {:ok, Keyword.delete(options, :api_key)}
    end
  end

  defp provider_has_key_setting?(provider) do
    case ReqLLM.provider(provider) do
      {:ok, module} ->
        Code.ensure_loaded?(module) and function_exported?(module, :default_env_key, 0)

      {:error, _reason} ->
        false
    end
  end

  # Vertex's key setting points to an optional ADC file. ReqLLM also resolves
  # metadata credentials at request time, so preflight cannot decide access
  # from this setting. An explicit host scope is checked independently.
  @doc false
  @spec api_key_preflight?(provider :: atom()) :: boolean()
  def api_key_preflight?(:google_vertex), do: false
  def api_key_preflight?(provider), do: provider_has_key_setting?(provider)

  defp check_key(model, opts) do
    with true <- api_key_preflight?(model.provider),
         {:error, hint} <- ReqLLM.Keys.get(model, opts) do
      {:error, {:missing_api_key, model.provider, hint}}
    else
      _otherwise -> :ok
    end
  end

  defp check_route_key(model, options) do
    routes = Keyword.get(options, :transport_routes, %{})

    case Map.get(routes, Atom.to_string(model.provider)) do
      nil ->
        :ok

      route when is_list(route) ->
        route_api_key(model, route, options) |> route_key_result()

      _invalid ->
        {:error,
         {:invalid_transport_route, ModelSpec.join(Atom.to_string(model.provider), model.id)}}
    end
  end

  defp route_key_result({:ok, _key}), do: :ok
  defp route_key_result({:error, _reason} = error), do: error

  defp route_api_key(logical_provider_or_model, route, options) do
    logical_provider = logical_provider(logical_provider_or_model)

    with {:ok, credential_provider} <- credential_provider(logical_provider_or_model, route),
         {:ok, key, _source} <- transport_key(credential_provider, route, options) do
      {:ok, key}
    else
      {:error, {:invalid_transport_route, _spec}} = error -> error
      {:error, hint} -> {:error, {:missing_api_key, logical_provider, hint}}
    end
  end

  defp transport_key(provider, route, options) do
    case ReqLLM.Keys.get(provider, options) do
      {:error, _reason} = missing ->
        case Keyword.fetch(route, :default_api_key) do
          {:ok, key} -> {:ok, key, :option}
          :error -> missing
        end

      found ->
        found
    end
  end

  defp credential_provider(logical_provider_or_model, route) do
    case Keyword.get(route, :credential_provider) do
      nil -> {:ok, logical_provider_or_model}
      provider when is_atom(provider) -> {:ok, provider}
      provider when is_binary(provider) -> credential_provider_atom(provider)
      _invalid -> {:error, {:invalid_transport_route, logical_spec(logical_provider_or_model)}}
    end
  end

  defp credential_provider_atom(provider) do
    case provider_atom(provider) do
      nil -> {:error, {:invalid_transport_route, provider}}
      provider -> {:ok, provider}
    end
  end

  defp logical_provider(%LLMDB.Model{provider: provider}), do: provider
  defp logical_provider(provider) when is_atom(provider), do: provider

  defp logical_spec(%LLMDB.Model{provider: provider, id: id}),
    do: ModelSpec.join(Atom.to_string(provider), id)

  defp logical_spec(provider) when is_atom(provider), do: Atom.to_string(provider)

  defp stream(request, model, provider_options, emit, %State{} = state) do
    options =
      provider_options
      |> PromptCache.options(model.provider)
      |> Keyword.merge(PromptCache.options(request.params, model.provider))
      |> put_local_max_tokens(model, state.local_max_tokens)
      |> wait_for_local_model(model, state.local_idle_timeout)
      |> put_pricing_context(request)
      |> Keyword.put(:transport_routes, Keyword.get(provider_options, :transport_routes, %{}))
      |> put_tools(request.tools)

    with {:ok, {target, options}} <- request_target(request.model, options) do
      stream_at(
        request,
        target,
        options,
        emit,
        state,
        model,
        served_window(state, model, provider_options)
      )
    end
  end

  # Only a model the person's own daemon serves: the moduledoc says why every
  # other model is left to its server. A limit already set wins, and so does
  # one the catalog publishes, which `req_llm` would send itself.
  defp put_local_max_tokens(options, %{provider: :ollama} = model, cap) when is_integer(cap) do
    if local_daemon?(options) and not output_limited?(options) and not published_limit?(model),
      do: Keyword.put(options, :max_tokens, cap),
      else: options
  end

  defp put_local_max_tokens(options, _model, _cap), do: options

  # Where `req_llm` itself looks before applying a catalog limit: the request
  # options, or the provider options in either key form.
  defp output_limited?(options) do
    nested = Keyword.get(options, :provider_options)
    Enum.any?(@output_limits, &(Keyword.has_key?(options, &1) or nested_limit?(nested, &1)))
  end

  defp nested_limit?(nested, key) when is_list(nested),
    do: Keyword.keyword?(nested) and Keyword.has_key?(nested, key)

  defp nested_limit?(nested, key) when is_map(nested),
    do: Map.has_key?(nested, key) or Map.has_key?(nested, Atom.to_string(key))

  defp nested_limit?(_nested, _key), do: false

  defp published_limit?(model) do
    case get_in(model.limits || %{}, [:output]) do
      limit when is_integer(limit) and limit > 0 -> true
      _unpublished -> false
    end
  end

  # Only for a host that chose no `:receive_timeout`. With no stream idle
  # timeout, `req_llm` applies `:receive_timeout` to semantic progress as
  # well, so a host that set it low to fail fast would lose that to a
  # five-minute default here.
  defp default_timeouts(options) do
    if Keyword.has_key?(options, :receive_timeout),
      do: options,
      else:
        options
        |> Keyword.put(:receive_timeout, @default_receive_timeout)
        |> default_stream_idle_timeout()
  end

  # `req_llm` reads its application environment when no option names one, so
  # a default here would override a host's `config :req_llm`.
  defp default_stream_idle_timeout(options) do
    if Keyword.has_key?(options, :stream_idle_timeout) or
         Application.get_env(:req_llm, :stream_idle_timeout) != nil,
       do: options,
       else: Keyword.put(options, :stream_idle_timeout, @default_stream_idle_timeout)
  end

  # Raised, never lowered: a host that allows a longer silence keeps it.
  # `:stream_idle_timeout` may come from the application environment instead
  # of an option, and `req_llm` would read it there.
  defp wait_for_local_model(options, %{provider: :ollama}, wait) when is_integer(wait) do
    if local_daemon?(options) do
      idle =
        Keyword.get_lazy(options, :stream_idle_timeout, fn ->
          Application.get_env(:req_llm, :stream_idle_timeout)
        end)

      options
      |> at_least(:receive_timeout, Keyword.get(options, :receive_timeout), wait)
      |> at_least(:stream_idle_timeout, idle, wait)
    else
      options
    end
  end

  defp wait_for_local_model(options, _model, _wait), do: options

  defp at_least(options, key, current, wait) when is_integer(current) and current < wait,
    do: Keyword.put(options, key, wait)

  defp at_least(options, _key, _current, _wait), do: options

  # Asked after the answer, when this request has loaded the model the way
  # every later request will find it: a `/v1` request carries no window, so
  # it gets the daemon's own, whatever another client loaded the model with.
  defp served_window(%State{ollama_window: true}, %{provider: :ollama} = model, options) do
    if local_daemon?(options) do
      url = daemon_url(model, options)
      id = wire_id(model)
      fn -> OllamaWindow.loaded(url, id) end
    end
  end

  defp served_window(_state, _model, _options), do: nil

  defp report_served_window(nil, _emit), do: :ok

  defp report_served_window(lookup, emit) do
    case lookup.() do
      window when is_integer(window) and window > 0 -> emit.({:context_window, window})
      _unknown -> :ok
    end
  end

  # stream_object/4 prepares a Req request before stripping stream-only
  # options in ReqLLM 1.26; adding pricing_context there raises an unknown
  # option error. Direct text calls accept this default; routes own theirs.
  defp put_pricing_context(options, %Request{output_schema: nil}),
    do: Keyword.put_new(options, :pricing_context, Pricing.pricing_context([]))

  defp put_pricing_context(options, %Request{}), do: options

  # `route` is nil on the direct path; the route hooks are identity for it.
  # `served`, also direct-only, asks what window the answer was served with.
  defp stream_at(request, target, options, emit, state, model, served \\ nil) do
    route = state.route
    ctx = context(%{request | params: options}, target)
    policy = PromptCache.policy(request, model, options, state.prompt_caching, route, target)
    {ctx, options} = PromptCache.apply_policy(policy, ctx, options)
    emit = price_usage(emit, request, route, policy, model, options)
    # Private to this request: a route's own stream bookkeeping uses another
    # reference, and must never receive these messages as its own.
    facts = make_ref()

    {outcome, metadata, reference} =
      case stream_response(request, target, options, ctx) do
        {:ok, response} ->
          {{result, reference}, metadata} =
            ResponseMetadata.capture(
              response,
              state.response_metadata,
              &process(&1, emit, route, facts)
            )

          {result, metadata, reference}

        {:error, reason} ->
          {{:error, Route.request_error(route, reason)}, %{}, nil}
      end

    # Drained either way, so nothing is left in a caller's mailbox. A route owns
    # the shape of the stream it relays — a gateway may re-frame it — so only a
    # request this adapter sent directly is judged by it.
    observed = stream_facts(facts)
    stream = if is_nil(route), do: observed, else: :routed
    emit.(ResponseMetadata.event(request, metadata, outcome, state.response_metadata))

    with {:ok, result} <- outcome,
         :ok <- judged_complete(result, stream, target, emit),
         {:ok, result} <- structured_response(request, result, emit),
         :ok <- check_answered(result, request.model) do
      Enum.each(calls(result.message, request.tools), &emit.({:tool_call, &1}))

      message =
        route
        |> Route.annotate_message(payload(result.message), result)
        |> confirm_access(result, target, route)
        |> preserve_replay(result.message, request.model, options)

      emit.({:message, message})
      if result.usage, do: emit.({:usage, json(result.usage)})
      report_served_window(served, emit)
      emit.({:done, result.finish_reason || :stop})
      if reference, do: Route.after_stream(route, request, reference)
      :ok
    else
      {:error, error} ->
        {:error,
         error
         |> stream_error(stream, target)
         |> ProviderError.recognize_overflow(wire_provider(target))}
    end
  end

  defp persistent?(params) do
    params[:reasoning_effort] in ["persistent", :persistent] or
      params[:persistent_reasoning] == true or
      get_in(params, [:provider_options, :persistent_reasoning]) == true
  end

  defp preserve_replay(payload, message, "openai:" <> _ = model, options) do
    with true <- persistent?(options),
         %{provider: :openai, items: [_ | _] = items} <- message.metadata[:responses_replay] do
      Map.put(payload, "responses_replay", %{"model" => model, "items" => json(items)})
    else
      _ -> payload
    end
  end

  defp preserve_replay(payload, _message, _model, _options), do: payload

  defp confirm_access(message, result, target, nil) do
    # Only the final Responses object supplies explicit confirmation.
    with "completed" <- get_in(result.provider_meta || %{}, ["status"]),
         program when program in ["standard", "daybreak_blue", "daybreak_red"] <-
           get_in(result.provider_meta, ["access_programs", "cyber"]),
         {:ok, %{provider: :openai} = model} <- ReqLLM.model(target),
         {:ok, :openai_responses, _, _} <- ReqLLM.RequestPlan.openai_surface(model) do
      Map.put(message, "confirmed_access_program", program)
    else
      _other -> message
    end
  end

  defp confirm_access(message, _result, _target, _route), do: message

  # ReqLLM reports an OpenAI-compatible server's error event — sent inside a
  # `200` stream, mid-answer — as the bare sentence, which classified as
  # `:other` and was never retried. `process/4` saw the event itself, so the
  # sentence is known to be the provider breaking off, not an untyped mystery.
  defp stream_error(detail, %{error: detail} = stream, target) when is_binary(detail),
    do: %Interrupted{
      provider: wire_provider(target),
      finish_reason: :error,
      detail: detail,
      code: Map.get(stream, :code)
    }

  defp stream_error(error, _stream, _target), do: error

  defp judged_complete(_result, :routed, _target, _emit), do: :ok

  defp judged_complete(result, stream, target, emit),
    do: check_complete(result, stream, target, emit)

  # Claude, spoken in Anthropic's own wire format: directly, or through a cloud
  # that hosts it. ReqLLM accepts the caching options for exactly these; any
  # other provider would reject them as unknown options.
  defp claude_wire?(target) do
    case {wire_provider(target), wire_model_id(target)} do
      {"anthropic", _model_id} ->
        true

      {provider, model_id}
      when provider in ~w(amazon_bedrock google_vertex azure) and is_binary(model_id) ->
        model_id |> String.downcase() |> String.contains?("claude")

      _other ->
        false
    end
  end

  defp wire_provider(target) when is_binary(target), do: ModelSpec.provider(target)

  defp wire_provider(%{provider: provider}) when is_atom(provider) and not is_nil(provider),
    do: Atom.to_string(provider)

  defp wire_provider(_target), do: nil

  defp wire_model_id(target) when is_binary(target), do: ModelSpec.model_id(target)
  defp wire_model_id(%{id: id}) when is_binary(id), do: id
  defp wire_model_id(_target), do: nil

  # What the stream said about itself while it ran: whether the provider sent
  # the terminal marker a finished answer carries, and the sentence and code of
  # an error it reported inside a successful response. The code is what tells
  # a policy refusal (`cyber_policy`) or an overflow from the provider breaking
  # off (#32). Gathered from the process's own mailbox, where `process/4` left
  # them.
  defp stream_facts(facts, acc \\ %{terminal?: false, error: nil, code: nil}) do
    receive do
      {^facts, :terminal} ->
        stream_facts(facts, %{acc | terminal?: true})

      {^facts, :error, detail, code} ->
        stream_facts(facts, %{acc | error: acc.error || detail, code: acc.code || code})
    after
      0 -> acc
    end
  end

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
  def check_complete(result, stream, target, emit) do
    case interruption(result, stream, target) do
      nil ->
        :ok

      interrupted ->
        keep_partial(result, emit)
        {:error, interrupted}
    end
  end

  defp interruption(%{finish_reason: :error}, stream, target),
    do: %Interrupted{
      provider: wire_provider(target),
      finish_reason: :error,
      detail: stream.error,
      code: Map.get(stream, :code)
    }

  defp interruption(result, %{error: detail} = stream, target) when is_binary(detail),
    do: %Interrupted{
      provider: wire_provider(target),
      finish_reason: Map.get(result, :finish_reason),
      detail: detail,
      code: Map.get(stream, :code)
    }

  # ReqLLM calls a stream that ended without its terminal event `:incomplete`.
  # For Claude that indicates a cut stream. Elsewhere it is left to
  # `check_answered/2`, which turns an empty `:incomplete` into an
  # `{:unanswered, model, finish}` failure that `Lemieux.Provider.Error`
  # files, like this one, under `:server`.
  defp interruption(%{finish_reason: finish}, %{terminal?: false}, target)
       when finish in [nil, :unknown, :incomplete] do
    if claude_wire?(target),
      do: %Interrupted{provider: wire_provider(target), finish_reason: finish}
  end

  defp interruption(_result, _stream, _target), do: nil

  defp keep_partial(result, emit) do
    case partial_payload(result) do
      nil -> :ok
      payload -> emit.({:message, Map.put(payload, "partial", true)})
    end

    if Map.get(result, :usage), do: emit.({:usage, json(result.usage)})
    :ok
  end

  defp partial_payload(%{message: %Message{} = message}) do
    payload = payload(message)
    if payload["content"] != [] or Map.has_key?(payload, "reasoning_details"), do: payload
  end

  defp partial_payload(_result), do: nil

  defp stream_response(%Request{output_schema: nil}, target, options, ctx),
    do: ReqLLM.stream_text(target, ctx, options)

  defp stream_response(%Request{} = request, target, options, ctx) do
    case ReqLLM.model(target) do
      {:ok, %{provider: :openai_codex} = model} ->
        CodexObject.stream(
          model,
          ctx,
          request.output_schema,
          options
        )

      _other ->
        ReqLLM.stream_object(target, ctx, request.output_schema, options)
    end
  end

  defp structured_response(%Request{output_schema: nil}, result, _emit), do: {:ok, result}

  defp structured_response(request, result, emit) do
    # ReqLLM's tool-based object mode retains a synthetic structured_output
    # call in the complete message. It is the requested answer, not a harness
    # tool: dispatching it produced an unavailable-tool error and spent the
    # research pipeline's only turn. Validate through ReqLLM before converting
    # it to the same JSON content its native object mode already supplies.
    structured_call(calls(result.message), request.output_schema, result, emit)
  end

  defp structured_call(
         [%{name: "structured_output", argument_error: reason}],
         _schema,
         _result,
         _emit
       ),
       do: {:error, {:invalid_structured_output, reason}}

  defp structured_call([%{name: "structured_output", arguments: object}], schema, result, emit) do
    with {:ok, _validated} <- ReqLLM.Schema.validate(object, ReqLLM.Schema.to_json(schema)) do
      text = JSON.encode!(object)
      thinking = Enum.filter(result.message.content, &(&1.type == :thinking))

      message = %{
        result.message
        | content: thinking ++ [ContentPart.text(text)],
          tool_calls: []
      }

      finish = if result.finish_reason == :tool_calls, do: :stop, else: result.finish_reason
      emit.({:text_delta, text})
      {:ok, %{result | message: message, object: object, finish_reason: finish}}
    end
  end

  defp structured_call(_calls, _schema, result, _emit), do: {:ok, result}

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
  def check_answered(result, model) do
    if answered?(result), do: :ok, else: {:error, unanswered(result, model)}
  end

  defp answered?(%{message: %Message{} = message} = result) do
    content?(message) or calls(message) != [] or result.finish_reason in [:stop, :end_turn, nil]
  end

  defp answered?(_result), do: true

  defp content?(%Message{content: content}) when is_list(content) do
    Enum.any?(content, &content_part?/1)
  end

  defp content?(_message), do: false

  defp content_part?(%{type: :object, object: object}) when is_map(object), do: true
  defp content_part?(%{text: text}) when is_binary(text), do: text != ""
  defp content_part?(_part), do: false

  defp unanswered(result, model) do
    {:unanswered, model, result.finish_reason}
  end

  defp put_tools(options, []), do: options
  defp put_tools(options, tools), do: Keyword.put(options, :tools, Enum.map(tools, &tool/1))

  defp request_options(options) do
    options
    |> OpenTelemetry.inject_req_options()
    |> Keyword.drop([:transport_routes, :catalog_fallbacks, :response_metadata])
    |> normalize_reasoning_effort()
  end

  defp normalize_reasoning_effort(options) do
    case Keyword.fetch(options, :reasoning_effort) do
      {:ok, effort} ->
        Keyword.put(
          options,
          :reasoning_effort,
          Reasoning.normalize_effort(effort)
        )

      :error ->
        options
    end
  end

  defp tool(tool) do
    ReqLLM.Tool.new!(
      name: Tool.name(tool),
      description: Tool.description(tool),
      parameter_schema: Tool.schema(tool),
      # req_llm can execute tools itself; lemieux does not let it. Execution goes
      # through `Lemieux.Tools.run/4`, which is where hooks, the transcript entry and
      # the crash handling live. The callback exists because the struct requires one,
      # and reaching it means something bypassed the loop.
      callback: fn _args ->
        raise "lemieux executes its own tools; req_llm should never call this"
      end
    )
  end

  defp calls(%Message{tool_calls: tool_calls}) when is_list(tool_calls) do
    tool_calls
    |> Enum.reject(&ReqLLM.ToolCall.builtin?/1)
    |> Enum.map(fn call ->
      arguments = call.function[:arguments] || call.function["arguments"]

      %{
        id: call.id,
        name: call.function[:name] || call.function["name"],
        arguments: normalized_arguments(arguments)
      }
      |> put_argument_error(arguments)
      |> put_lost_arguments(call)
    end)
  end

  defp calls(_message), do: []

  # Models fill optional parameters they mean to leave out with `null` or `""`:
  # `bash` handed a command beside `task_id: null` refused it as asking for two
  # things at once. A declared, optional property set to either is dropped
  # here, once, for every tool, rather than each tool learning to ignore it.
  # Required properties are left alone — `""` is a real value for `edit`'s `new`
  # — and so are properties the schema does not declare, which the tool itself
  # should refuse rather than have silently disappear.
  defp calls(message, tools) do
    optional = optional_properties(tools)
    message |> calls() |> Enum.map(&without_absent(&1, Map.get(optional, &1.name)))
  end

  defp without_absent(call, nil), do: call

  defp without_absent(%{arguments: arguments} = call, optional) do
    kept =
      Map.reject(arguments, fn {key, value} ->
        value in [nil, ""] and MapSet.member?(optional, key)
      end)

    %{call | arguments: kept}
  end

  defp optional_properties(tools) do
    Map.new(tools, &{Tool.name(&1), optional_keys(Tool.schema(&1))})
  end

  defp optional_keys(schema) when is_map(schema) do
    case Map.get(schema, "properties") || Map.get(schema, :properties) do
      properties when is_map(properties) ->
        required = Map.get(schema, "required") || Map.get(schema, :required) || []

        properties
        |> Map.keys()
        |> MapSet.new(&to_string/1)
        |> MapSet.difference(MapSet.new(List.wrap(required), &to_string/1))

      _none ->
        MapSet.new()
    end
  end

  @doc """
  Decodes the arguments exactly as the provider supplied them.

  Kept public because malformed calls are an observable provider-boundary
  contract and embedders need to test it without constructing a live stream.
  A non-object JSON value is invalid for a tool even though it is valid JSON.
  """
  @spec decode_arguments(arguments :: term()) :: {:ok, map()} | {:error, term()}
  def decode_arguments(arguments) when is_map(arguments), do: {:ok, arguments}

  def decode_arguments(json) when is_binary(json) do
    case JSON.decode(json) do
      {:ok, arguments} when is_map(arguments) -> {:ok, arguments}
      {:ok, other} -> {:error, {:expected_object, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  def decode_arguments(other), do: {:error, {:expected_object, other}}

  defp normalized_arguments(arguments) do
    case decode_arguments(arguments) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> %{}
    end
  end

  defp put_argument_error(call, arguments) do
    case decode_arguments(arguments) do
      {:ok, _decoded} -> call
      {:error, reason} -> Map.put(call, :argument_error, reason)
    end
  end

  # ReqLLM decodes streamed argument fragments itself. When they do not
  # decode (a call the output limit cut off mid-string), it logs `args_lost`,
  # marks the call's metadata and hands the call over with its empty default
  # arguments, which decode perfectly well. Read only as arguments, that was
  # a `write` with no path and no content, run as though the model had sent
  # it; the mark is what says the call never arrived whole.
  defp put_lost_arguments(entry, call) do
    case ReqLLM.ToolCall.metadata(call) do
      %{error: {:args_lost, reason}} -> Map.put_new(entry, :argument_error, {:args_lost, reason})
      _whole -> entry
    end
  end

  defp process(response, emit, route, facts) do
    reference = make_ref()
    response = Route.observe_stream(route, response, reference)

    result =
      StreamResponse.process_stream(response,
        on_result: &emit.({:text_delta, &1}),
        on_thinking: &emit.({:thinking_delta, &1}),
        # A tool call's name arrives when the provider opens it and its arguments arrive
        # as `tool_call_args` fragments on meta chunks. Neither is the call — `calls/1`
        # reads the assembled message for that — but together they are the only sign of
        # life while a model writes a long file.
        on_tool_call: &emit.({:tool_call_delta, call_opened(&1)}),
        on_meta: fn chunk ->
          note_stream_fact(chunk, facts)
          emit_argument_fragment(chunk, emit)
        end
      )

    {Route.finish_stream(route, result, reference), reference}
  end

  # Callbacks run in this process while it consumes the stream, so what they
  # notice is sent to the process itself and read back, in order, once the
  # stream is over — the same way `Lemieux.Session` drains a summary.
  defp note_stream_fact(%{metadata: metadata}, facts) when is_map(metadata) do
    if (metadata[:terminal?] || metadata["terminal?"]) == true,
      do: send(self(), {facts, :terminal})

    case metadata[:error] || metadata["error"] do
      detail when is_binary(detail) and detail != "" ->
        send(self(), {facts, :error, detail, error_code(metadata)})

      _none ->
        :ok
    end
  end

  defp note_stream_fact(_chunk, _facts), do: :ok

  defp error_code(metadata) do
    case metadata[:error_code] || metadata["error_code"] do
      code when is_binary(code) and code != "" -> code
      code when is_integer(code) -> Integer.to_string(code)
      _none -> nil
    end
  end

  defp call_opened(chunk) do
    index = chunk.metadata[:index] || chunk.metadata["index"]
    delta = %{name: chunk.name}
    if is_integer(index), do: Map.put(delta, :index, index), else: delta
  end

  defp emit_argument_fragment(%{metadata: %{tool_call_args: %{fragment: fragment} = args}}, emit)
       when is_binary(fragment) and fragment != "" do
    delta = %{fragment: fragment}
    index = args[:index]

    emit.(
      {:tool_call_delta, if(is_integer(index), do: Map.put(delta, :index, index), else: delta)}
    )
  end

  defp emit_argument_fragment(_chunk, _emit), do: :ok

  defp payload(%Message{content: content} = message) when is_list(content) do
    parts = %{"content" => Enum.flat_map(content, &part/1)}

    case message.reasoning_details do
      details when is_list(details) and details != [] ->
        Map.put(parts, "reasoning_details", json(details))

      _absent ->
        parts
    end
  end

  defp payload(_message), do: %{"content" => []}

  defp part(%ContentPart{type: :text, text: text}) when is_binary(text) do
    [%{"type" => "text", "text" => text}]
  end

  defp part(%ContentPart{type: :thinking, text: text}) when is_binary(text) do
    [%{"type" => "thinking", "text" => text}]
  end

  # ReqLLM 1.21 materializes complete JSON text as an object part, even for
  # stream_text. Dropping it erased valid public advice when the final message
  # replaced the streamed deltas. Serialize the public object at our boundary;
  # never substitute reasoning or relax the guide's semantic validation.
  defp part(%{type: :object, object: object}) when is_map(object) do
    [%{"type" => "text", "text" => JSON.encode!(object)}]
  end

  defp part(_other), do: []

  # req_llm speaks in atom-keyed maps; entries are JSON all the way down (see
  # `Lemieux.Entry`), so everything crossing this boundary is converted rather
  # than trusted to survive a round trip through a file.
  defp json(value) when is_struct(value), do: value |> Map.from_struct() |> json()

  defp json(value) when is_map(value) do
    Map.new(value, fn {key, inner} -> {to_string(key), json(inner)} end)
  end

  defp json(value) when is_list(value), do: Enum.map(value, &json/1)

  defp json(value) when is_atom(value) and not is_boolean(value) and not is_nil(value) do
    to_string(value)
  end

  defp json(value), do: value

  # Provider errors stay typed. Formatting belongs at the subscriber or
  # transcript presentation boundary; retaining the struct here is what lets
  # the session honor retry-after and recognize a context-window overflow.
  defdelegate message(error), to: ProviderError
end
