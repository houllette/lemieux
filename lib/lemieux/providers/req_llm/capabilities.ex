defmodule Lemieux.Providers.ReqLLM.Capabilities do
  @moduledoc false

  alias Lemieux.ModelSpec
  alias Lemieux.Provider.Priority
  alias Lemieux.Provider.Route
  alias Lemieux.Providers.ReqLLM.Connection
  alias Lemieux.Providers.ReqLLM.PriceBands
  alias Lemieux.Providers.ReqLLM.State
  alias Lemieux.Request
  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.RequestPlan

  # General-purpose models whose Responses API accepts explicit Standard.
  # The picker uses the catalog's Responses capability and accepts the
  # connection's configured API base URL.
  @standard_access_models ~w(gpt-6-sol gpt-6-luna gpt-6.2-astra gpt-6.2-sol gpt-6.1-sol gpt-6.1-terra gpt-6-astra)

  @doc "Returns picker metadata for direct-connection models."
  @spec model_metadata(state :: State.t()) :: %{optional(String.t()) => map()}
  def model_metadata(%State{} = state) do
    for id <- @standard_access_models,
        spec = "openai:" <> id,
        advertise_standard_access?(spec, state),
        into: %{},
        do: {spec, %{standard_access?: true}}
  end

  @doc "Returns available reasoning effort values for a direct model specification."
  @spec reasoning_efforts(state :: State.t(), spec :: String.t()) :: [String.t()]
  def reasoning_efforts(%State{} = state, spec) do
    case Connection.model(spec) do
      {:ok, model} -> reasoning_choices(model, state.options)
      {:error, _reason} -> []
    end
  rescue
    # Capability discovery must not make a model unusable when the catalog is
    # unavailable or an older database has an unexpected shape.
    _error -> []
  end

  @doc "Prepends the adapter's default sentinel to a non-empty list of reasoning efforts."
  @spec with_default_effort(values :: [String.t()]) :: [String.t()]
  def with_default_effort([]), do: []
  def with_default_effort(values), do: Enum.uniq(["default" | values])

  @doc "Returns faster-service modes supported by a direct model specification."
  @spec fast_modes(state :: State.t(), spec :: String.t()) :: [String.t()]
  def fast_modes(%State{} = direct, spec) do
    options = Connection.endpoint_options(direct, ModelSpec.provider(spec))

    if fast_transport?(options, spec),
      do: Enum.filter(["fast", "ultrafast"], &(not is_nil(fast_tier(spec, &1)))),
      else: []
  end

  @doc "Returns service priority tiers supported by a direct model specification."
  @spec priority_tiers(state :: State.t(), spec :: String.t()) :: [Priority.choice()]
  def priority_tiers(%State{} = direct, spec) do
    options = Connection.endpoint_options(direct, ModelSpec.provider(spec))

    for {mode, _wire} <- direct_priorities(spec, options),
        do: {mode, priority_description(ModelSpec.provider(spec), mode)}
  end

  @doc "Refuses direct-only standard access requests on a routed connection."
  @spec routed_access(request :: Request.t()) ::
          :ok | {:error, {:standard_access_unsupported, String.t()}}
  def routed_access(%Request{} = request) do
    if request.params[:standard_access] == true,
      do: {:error, {:standard_access_unsupported, request.model}},
      else: :ok
  end

  @doc "Checks requested fast-mode or priority options against a route's advertised tiers."
  @spec routed_fast_mode(route :: Route.t(), request :: Request.t()) :: :ok | {:error, tuple()}
  def routed_fast_mode(route, %Request{} = request) do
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

  @doc "Applies reasoning mode, access program, and priority options for a direct target."
  @spec apply_request_policy(spec :: String.t(), options :: keyword()) ::
          {:ok, keyword()} | {:error, term()}
  def apply_request_policy(spec, options) do
    with {:ok, options} <- reasoning_mode(spec, options),
         {:ok, options} <- standard_access_options(spec, options) do
      priority_options(options, spec)
    end
  end

  @doc "Translates `:fast_mode` into the model's wire `:service_tier` option."
  @spec fast_options(options :: keyword(), spec :: String.t()) :: keyword()
  def fast_options(options, spec) do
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

  @doc "Returns long-context price tiers for standard direct OpenAI and Google requests."
  @spec compaction_price_tiers(provider_state :: term(), request :: Request.t()) :: [map()]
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
         {:ok, :openai_responses, _, _} <- RequestPlan.openai_surface(resolved) do
      {:ok, resolved}
    else
      _other -> :unsupported
    end
  end

  defp standard_access_model(_spec, _options), do: :unsupported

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
         {:ok, :openai_responses, _, _} <- RequestPlan.openai_surface(model) do
      :persistent_reasoning in OpenAI.supported_provider_options()
    else
      _ -> false
    end
  end

  defp persistent_supported?(_model, _options), do: false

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

  defp put_fast_tier(options, nil), do: Keyword.delete(options, :service_tier)
  defp put_fast_tier(options, tier), do: Keyword.put(options, :service_tier, tier)

  defp standard_prices?(options, spec) do
    fast_transport?(options, spec) and
      Priority.requested(options) in [nil, "standard"] and
      options[:service_tier] in [nil, "default", "standard"] and
      options[:provider_options] in [nil, []] and
      options[:regional_processing] in [nil, false] and
      is_nil(options[:pricing_context]) and is_nil(options[:cached_content]) and
      is_nil(options[:req_http_options])
  end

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
end
