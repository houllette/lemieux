defmodule Lemieux.Provider.Route do
  @moduledoc """
  A destination that owns which models exist and where a request goes, for an
  adapter that owns only how a request is encoded and streamed.

  `Lemieux.Providers.ReqLLM` normally answers every question about a model
  from `req_llm`'s catalog and sends the request wherever `req_llm` sends that
  provider's traffic. A gateway changes every one of those answers at once:
  its catalog is the authority on which models the key may use, its ceilings
  are the context window, its policy decides which upstream serves the
  request, and its response headers say what actually served it. Before this
  behaviour the adapter branched on `%State{ixway: ...}` in six callbacks and
  called `Lemieux.Ixway` by name, while `Lemieux.Ixway` matched the adapter's
  state struct back — a two-file compile cycle `mix xref graph --format
  cycles` reported, and a second gateway would have meant a seventh branch in
  each callback. Now the adapter holds a `{module, state}` pair and asks it.
  Both `Lemieux.Ixway` and `Lemieux.CodexPooler` implement this contract.
  The adapter needs no knowledge of either gateway.

  ## What a route owns and what it does not

  A route owns discovery, selection and validation, the wire target (the
  model `req_llm` will encode for and the request options that go with it,
  credentials and base URL included), the context window, the reasoning
  effort menu and, optionally, a pessimistic cost estimate and whatever the
  response disclosed about routing. It does not own encoding, tool calling,
  structured output, SSE framing or error typing — those stay `req_llm`'s —
  and it does not own admission or retries, which are
  `Lemieux.Provider.Admission`'s and the session's.

  A route excludes the adapter's direct-provider options. `:api_key`,
  `:api_keys`, `:api_key_defaults`, `:api_key_provider`, `:base_url` and
  `:transport_routes` are refused alongside `:route`, because a gateway that
  could fall back to a direct credential on a bad day would be sending a
  tenant's traffic somewhere its policy never approved.

  ## Errors

  A route returns its own typed reasons, and they travel unchanged through
  `Lemieux.Provider.run/3` and `Lemieux.Provider.validate_model/3`. A reason
  a person will read should describe itself — an exception struct whose
  `message/1` produces the sentence, as `Lemieux.Ixway.Error` does — because
  `Lemieux.Provider.Error.message/1` renders exceptions and deliberately
  knows no gateway's vocabulary.

  ## Preparation: discovery and the default model

  Two optional callbacks are for the host that *starts* a session rather
  than for the adapter that runs its requests. `c:ready/1` is where a route
  fetches whatever it must know before it can answer — a catalogue, a
  policy — and a route whose state is complete returns it unchanged;
  `c:default_model/1` is the model the route advertises when a person named
  none, as `ixway:@default` asks for. `prepare/2` is the one sequence every
  host runs them in: ready the route, resolve `NAME:@default`
  (`Lemieux.ModelSpec.default_selection?/1`) through the default, then
  check the model with `c:validate_model/3`, so a session never records a
  model its route does not list. `Lemieux.Ixway.prepare/2` used to be that
  sequence spelt for one gateway, and the CLI called it by name; now the
  CLI prepares any registered route the same way (`Lemieux.CLI.Routes`),
  and an extension's route gets the TUI's prefetch, the startup resolution
  and the resume checks without implementing any of them.

  ## The streaming hooks

  Four optional callbacks bracket one streamed response. `c:observe_stream/3`
  may extend the `ReqLLM.StreamResponse` before consumption. The shipped
  route appends a tail to read headers after the last chunk, the only
  moment `req_llm` exposes them. `c:finish_stream/3` may attach what it
  learned to the consumed result. `c:annotate_message/3` may add route-owned
  keys to the JSON-shaped assistant message before emission. `c:after_stream/3`
  runs after the terminal provider event and may start a noncritical task.
  It must return without waiting for that task.

  `c:observe_stream/3`, `c:finish_stream/3` and `c:after_stream/3` share a
  request reference so a route can send itself a message from the stream's
  tail and read it when the request finishes. The wrappers accept `nil`
  so the adapter can use the same path for direct and routed requests.
  """

  alias Lemieux.ModelSpec
  alias Lemieux.Provider.Priority
  alias Lemieux.Request

  @typedoc "An implementation module paired with its own state."
  @type t :: {module(), state :: term()}

  @typedoc """
  What one request is sent as: anything `ReqLLM.stream_text/3` accepts as a
  model, with the request options that go with it.
  """
  @type target :: {model :: term(), options :: keyword()}

  @typedoc "A consumed stream, as `ReqLLM.StreamResponse.process_stream/2` returns it."
  @type result :: {:ok, ReqLLM.Response.t()} | {:error, term()}

  @doc """
  Lists the model specifications this route can serve.

  `opts` are the filters `Lemieux.Provider.available_models/2` documents —
  `:provider`, `:scope`, `:require` — and a route that is not the provider
  asked about answers `[]` rather than its whole catalog.
  """
  @callback available_models(state :: term(), opts :: keyword()) :: [String.t()]

  @doc "Optional picker metadata keyed by model specification; never controls admission."
  @callback model_metadata(state :: term()) :: %{optional(String.t()) => map()}

  @doc "Checks that `model` may run with `tools`, before a session adopts it."
  @callback validate_model(state :: term(), model :: String.t(), tools :: [term()]) ::
              :ok | {:error, term()}

  @doc "How many tokens `model`'s window holds here, or `nil` when the route does not say."
  @callback context_window(state :: term(), model :: String.t()) :: pos_integer() | nil

  @doc """
  The reasoning-effort values `model` accepts, least effort first.

  Without the adapter's `"default"` sentinel: that means sending no effort
  at all and is the adapter's idea, not the route's, so the adapter adds it.
  """
  @callback reasoning_efforts(state :: term(), model :: String.t()) :: [String.t()]

  @doc """
  Faster-service modes accepted by this model through this route.

  Optional; absent means none. Return logical names such as `"fast"` and
  `"ultrafast"` only when the route can translate them to a supported wire
  setting. `c:target/3` receives `:fast_mode` in the request and options and
  owns that translation; `"off"` means ordinary service. Model names alone
  cannot establish a gateway's capabilities or the caller's entitlement.
  """
  @callback fast_modes(state :: term(), model :: String.t()) :: [String.t()]

  @doc "Advertises tiers the route can encode from the request's `:priority` parameter."
  @callback priority_tiers(state :: term(), model :: String.t()) :: [
              Priority.choice()
            ]

  @doc """
  Readies the route to answer: discovery, a catalogue refresh, a policy read.

  Optional. A host runs it for the route the start model is on — before the
  terminal UI opens, and in `prepare/2` before a session starts — and may
  run it more than once, so a route whose state already holds what it needs
  returns it unchanged rather than asking again. A failure is the route's
  own typed reason and stops the start.

  It is not run for every registered route: a host may ask a route it has
  not readied about its models — the terminal UI's `/provider NAME` lists
  them — so `c:available_models/2` and `c:validate_model/3` must answer
  from an unreadied state as well, from a catalogue the state already holds
  or by discovering then, as `Lemieux.Ixway` does. Absent, the state is
  ready as it is.
  """
  @callback ready(state :: term()) :: {:ok, state :: term()} | {:error, term()}

  @doc """
  The model specification this route advertises as its default, under the
  route's own name.

  Optional. What `NAME:@default` resolves to, before a session records its
  model; a route with no advertised default answers `{:error, reason}` with
  a reason that says to choose one. Absent, `NAME:@default` is refused with
  `{:error, {:no_default_model, NAME}}`.
  """
  @callback default_model(state :: term()) :: {:ok, String.t()} | {:error, term()}

  @doc """
  Resolves the wire target for one request.

  `options` are the adapter's provider options merged with the request's own
  parameters. The route decides which of them may cross to the wire: a
  session parameter must never be able to replace the destination, its
  credential or its headers, and the shipped route takes an allowlist.
  """
  @callback target(state :: term(), request :: Request.t(), options :: keyword()) ::
              {:ok, target()} | {:error, term()}

  @doc """
  Whether this request's wire target accepts a session-derived `prompt_cache_key`.

  Optional; absent means `false`. The adapter adds no caching options to a
  route without this opt-in, even when its target speaks OpenAI. A route may
  decide per request. Opting in uses the same opaque, actor-specific key as
  direct OpenAI requests, retains an explicit host key and consumes `false`
  as an opt-out. `c:target/3` must preserve any host cache key it accepts in
  the returned options; this callback changes no destination or credential.
  """
  @callback prompt_cache_key?(state :: term(), request :: Request.t()) :: boolean()

  @doc "A pessimistic USD estimate, or `nil` when the route cannot price the request. Absent means `nil`."
  @callback estimate_cost(state :: term(), request :: Request.t()) :: number() | nil

  @doc "Sees the response before its stream is consumed; may extend the stream."
  @callback observe_stream(
              state :: term(),
              response :: ReqLLM.StreamResponse.t(),
              reference :: reference()
            ) :: ReqLLM.StreamResponse.t()

  @doc "Normalizes an error returned before a streaming response opens."
  @callback request_error(state :: term(), reason :: term()) :: term()

  @doc "Sees the consumed result; may attach what the stream disclosed."
  @callback finish_stream(state :: term(), result :: result(), reference :: reference()) ::
              result()

  @doc "Starts optional work after the successful response has been emitted; it must not delay the answer."
  @callback after_stream(state :: term(), request :: Request.t(), reference :: reference()) ::
              :ok

  @doc "Sees the assistant message about to be emitted; may add route-owned keys."
  @callback annotate_message(state :: term(), message :: map(), response :: ReqLLM.Response.t()) ::
              map()

  @optional_callbacks fast_modes: 2,
                      priority_tiers: 2,
                      model_metadata: 1,
                      ready: 1,
                      default_model: 1,
                      prompt_cache_key?: 2,
                      estimate_cost: 2,
                      observe_stream: 3,
                      finish_stream: 3,
                      request_error: 2,
                      after_stream: 3,
                      annotate_message: 3

  @doc "Lists the models `route` can serve; see `c:available_models/2`."
  @spec available_models(route :: t(), opts :: keyword()) :: [String.t()]
  def available_models({module, state}, opts) when is_atom(module) and is_list(opts),
    do: module.available_models(state, opts)

  @doc "Returns optional model presentation metadata without affecting route selection."
  @spec model_metadata(route :: t()) :: %{optional(String.t()) => map()}
  def model_metadata({module, state}) when is_atom(module) do
    if implements?(module, :model_metadata, 1), do: module.model_metadata(state), else: %{}
  end

  @doc "Validates `model` with `tools` against `route`; see `c:validate_model/3`."
  @spec validate_model(route :: t(), model :: String.t(), tools :: [term()]) ::
          :ok | {:error, term()}
  def validate_model({module, state}, model, tools) when is_atom(module) and is_binary(model),
    do: module.validate_model(state, model, tools)

  @doc "The context window `route` reports for `model`; see `c:context_window/2`."
  @spec context_window(route :: t(), model :: String.t()) :: pos_integer() | nil
  def context_window({module, state}, model) when is_atom(module) and is_binary(model),
    do: module.context_window(state, model)

  @doc "The reasoning efforts `route` reports for `model`; see `c:reasoning_efforts/2`."
  @spec reasoning_efforts(route :: t(), model :: String.t()) :: [String.t()]
  def reasoning_efforts({module, state}, model) when is_atom(module) and is_binary(model),
    do: module.reasoning_efforts(state, model)

  @doc "The route's optional faster-service vocabulary; empty when absent."
  @spec fast_modes(route :: t(), model :: String.t()) :: [String.t()]
  def fast_modes({module, state}, model) when is_atom(module) and is_binary(model) do
    if implements?(module, :fast_modes, 2), do: module.fast_modes(state, model), else: []
  end

  @doc "The service tiers advertised by the route, including Standard."
  @spec priority_tiers(t(), String.t()) :: [Priority.choice()]
  def priority_tiers({module, state} = route, model) do
    choices =
      if implements?(module, :priority_tiers, 2),
        do: module.priority_tiers(state, model),
        else: Priority.legacy_choices(fast_modes(route, model))

    Priority.choices(choices)
  end

  @doc "Resolves the wire target for `request` through `route`; see `c:target/3`."
  @spec target(route :: t(), request :: Request.t(), options :: keyword()) ::
          {:ok, target()} | {:error, term()}
  def target({module, state}, %Request{} = request, options)
      when is_atom(module) and is_list(options) do
    request = %{request | params: service_params(module, request.params)}
    module.target(state, request, service_params(module, options))
  end

  # Old routes understand the fast-mode vocabulary. Routes that never opted
  # into service selection receive only their original generation parameters.
  defp service_params(module, params) do
    cond do
      implements?(module, :priority_tiers, 2) -> params
      implements?(module, :fast_modes, 2) -> Priority.legacy_params(params, true)
      true -> Priority.clear(params)
    end
  end

  @doc "Whether the route opts this request into session-derived cache keys; false when absent."
  @spec prompt_cache_key?(route :: t(), request :: Request.t()) :: boolean()
  def prompt_cache_key?({module, state}, %Request{} = request) when is_atom(module) do
    implements?(module, :prompt_cache_key?, 2) and
      module.prompt_cache_key?(state, request) == true
  end

  @doc "Readies `route`; identity for a route without the callback. See `c:ready/1`."
  @spec ready(route :: t()) :: {:ok, t()} | {:error, term()}
  def ready({module, state}) when is_atom(module) do
    if implements?(module, :ready, 1) do
      with {:ok, state} <- module.ready(state), do: {:ok, {module, state}}
    else
      {:ok, {module, state}}
    end
  end

  @doc """
  The model `route` advertises as its default; see `c:default_model/1`.

  `name` is the route's registered name, for the refusal when the callback
  is absent and for checking that the answer is one of the route's own
  models: a default under another provider's name would be dispatched to
  that provider, which is exactly the fallback a route exists to rule out.
  """
  @spec default_model(route :: t(), name :: String.t()) :: {:ok, String.t()} | {:error, term()}
  def default_model({module, state}, name) when is_atom(module) and is_binary(name) do
    with true <- implements?(module, :default_model, 1),
         {:ok, model} when is_binary(model) <- module.default_model(state) do
      if ModelSpec.provider(model) == name,
        do: {:ok, model},
        else: {:error, {:default_model_outside_route, name, model}}
    else
      false -> {:error, {:no_default_model, name}}
      {:ok, other} -> {:error, {:default_model_outside_route, name, other}}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Readies `route` and resolves `model` for a session about to start.

  `model` is a specification under the route's name: `NAME:@default` resolves
  through `default_model/2`, anything else is checked with
  `c:validate_model/3` and no tools, which is the "does this model exist
  here" question. Returns the readied route and the model the session should
  record. This is the preparation every host runs before a routed session
  starts — `Lemieux.CLI.Runtime` for a new session and a resume, the
  terminal UI for its prefetch — so a route implements the two callbacks
  and gets all three.
  """
  @spec prepare(route :: t(), model :: String.t()) ::
          {:ok, t(), String.t()} | {:error, term()}
  def prepare({module, _state} = route, model) when is_atom(module) and is_binary(model) do
    with {:ok, route} <- ready(route),
         {:ok, model} <- selected(route, model),
         :ok <- validate_model(route, model, []) do
      {:ok, route, model}
    end
  end

  defp selected(route, model) do
    if ModelSpec.default_selection?(model),
      do: default_model(route, ModelSpec.provider(model)),
      else: {:ok, model}
  end

  @doc "The route's cost estimate for `request`, or `nil` without a route or a callback."
  @spec estimate_cost(route :: t() | nil, request :: Request.t()) :: number() | nil
  def estimate_cost({module, state}, %Request{} = request) when is_atom(module) do
    if implements?(module, :estimate_cost, 2), do: module.estimate_cost(state, request)
  end

  def estimate_cost(nil, %Request{}), do: nil

  @doc "Lets `route` see a response before it is consumed; identity without one."
  @spec observe_stream(route :: t() | nil, response :: term(), reference :: reference()) :: term()
  def observe_stream({module, state}, response, reference)
      when is_atom(module) and is_reference(reference) do
    if implements?(module, :observe_stream, 3),
      do: module.observe_stream(state, response, reference),
      else: response
  end

  def observe_stream(nil, response, reference) when is_reference(reference), do: response

  @doc "Interprets a request-opening error according to its route, when implemented."
  @spec request_error(t() | nil, term()) :: term()
  def request_error(nil, reason), do: reason

  def request_error({module, state}, reason) do
    if implements?(module, :request_error, 2),
      do: module.request_error(state, reason),
      else: reason
  end

  @doc "Lets `route` finish a consumed result; identity without one."
  @spec finish_stream(route :: t() | nil, result :: term(), reference :: reference()) :: term()
  def finish_stream({module, state}, result, reference)
      when is_atom(module) and is_reference(reference) do
    if implements?(module, :finish_stream, 3),
      do: module.finish_stream(state, result, reference),
      else: result
  end

  def finish_stream(nil, result, reference) when is_reference(reference), do: result

  @doc "Lets a route start noncritical work after the terminal provider event."
  @spec after_stream(route :: t() | nil, request :: Request.t(), reference :: reference()) :: :ok
  def after_stream({module, state}, %Request{} = request, reference)
      when is_atom(module) and is_reference(reference) do
    if implements?(module, :after_stream, 3),
      do: module.after_stream(state, request, reference),
      else: :ok
  end

  def after_stream(nil, %Request{}, reference) when is_reference(reference), do: :ok

  # A failure after stream consumption can skip after_stream/3. Discard
  # only receipts for this request so they cannot linger in the caller's mailbox.
  @doc false
  @spec drain_receipt(reference :: reference()) :: :ok
  def drain_receipt(reference) do
    receive do
      {^reference, :receipt, _receipt} -> drain_receipt(reference)
    after
      0 -> :ok
    end
  end

  @doc "Lets `route` add its own keys to an assistant message; identity without one."
  @spec annotate_message(route :: t() | nil, message :: map(), response :: term()) :: map()
  def annotate_message({module, state}, message, response)
      when is_atom(module) and is_map(message) do
    if implements?(module, :annotate_message, 3),
      do: module.annotate_message(state, message, response),
      else: message
  end

  def annotate_message(nil, message, _response) when is_map(message), do: message

  # `function_exported?/3` answers false for a module that has not been loaded
  # yet, and the optional hooks can be the first thing asked of a route in a
  # release that loads modules on demand.
  defp implements?(module, name, arity),
    do: Code.ensure_loaded?(module) and function_exported?(module, name, arity)
end
