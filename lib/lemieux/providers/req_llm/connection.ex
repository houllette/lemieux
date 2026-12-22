defmodule Lemieux.Providers.ReqLLM.Connection do
  @moduledoc false

  alias Lemieux.ModelSpec
  alias Lemieux.OpenTelemetry
  alias Lemieux.Providers.ReqLLM.PromptCache
  alias Lemieux.Providers.ReqLLM.ResponseMetadata
  alias Lemieux.Providers.ReqLLM.State
  alias ReqLLM.Provider.Reasoning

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

  @doc "Checks the model credentials and direct chat transport before starting a session."
  @spec validated_connection(state :: State.t(), model :: LLMDB.Model.t(), spec :: String.t()) ::
          {:ok, keyword()} | {:error, term()}
  def validated_connection(state, model, spec) do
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

  # Whether the model database has anything to say about this model at all. Every
  # locally-served model answers no: Ollama resolves `ollama:qwen3.8:27b-mxfp8`
  # happily and reports `capabilities: nil`, because nobody published a datasheet
  # for last night's quantisation. Reading that absence as "cannot use tools, does
  # not think" makes every local model useless through checks meant to help, so the
  # capability checks act only on data that exists.
  @doc "Checks whether a catalog model has published capabilities."
  @spec described?(model :: term()) :: boolean()
  def described?(%{capabilities: capabilities}) when is_map(capabilities),
    do: map_size(capabilities) > 0

  def described?(_model), do: false

  # Provider names are `req_llm`'s own atoms, so they already exist by the
  # time a transcript is read back. A name this build has never heard of
  # becomes nil rather than a new atom minted from a file.
  @doc "Resolves a provider name only if its atom already exists."
  @spec provider_atom(name :: atom() | String.t()) :: atom() | nil
  def provider_atom(nil), do: nil
  def provider_atom(name) when is_atom(name), do: name

  def provider_atom(name) when is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  @doc "Resolves the logical model using the route's model provider when supplied."
  @spec resolve_model(String.t(), keyword()) :: {:ok, LLMDB.Model.t()} | {:error, term()}
  def resolve_model(spec, options) do
    routes = Keyword.get(options, :transport_routes, %{})
    route = Map.get(routes, ModelSpec.provider(spec), [])
    routed_model(spec, ModelSpec.model_id(spec), route)
  end

  @doc "Resolves a model for an individual transport route."
  @spec routed_model(spec :: String.t(), model_id :: String.t() | nil, route :: term()) ::
          {:ok, LLMDB.Model.t()} | {:error, term()}
  def routed_model(spec, model_id, route) when is_binary(model_id) and is_list(route) do
    case Keyword.get(route, :model_provider) do
      nil -> ReqLLM.model(spec)
      provider -> ReqLLM.model(%{provider: provider, id: model_id})
    end
  end

  def routed_model(spec, _model_id, _route), do: ReqLLM.model(spec)

  @doc "Wraps a failed catalog lookup with the requested model name."
  @spec model(spec :: String.t(), options :: keyword()) ::
          {:ok, LLMDB.Model.t()} | {:error, term()}
  def model(spec, options \\ []) do
    case resolve_model(spec, options) do
      {:ok, model} -> {:ok, model}
      {:error, error} -> {:error, {:unknown_model, spec, error}}
    end
  end

  @doc "Validates adapter options and separates them from options forwarded to ReqLLM."
  @spec build_state(opts :: keyword()) :: State.t()
  def build_state(opts) do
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
      local_max_tokens:
        optional_positive(opts, :local_max_tokens, State.default_local_max_tokens()),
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
            ":ixway is not an option of #{inspect(Lemieux.Providers.ReqLLM)}.new/1. Build a gateway-routed " <>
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

  @doc "Accepts both the current provider state and a legacy keyword list."
  @spec normalize_state(state :: State.t() | keyword()) :: State.t()
  def normalize_state(%State{} = state), do: state

  # The callback module and its keyword state predate State. Keep accepting the
  # old shape because host provider wrappers delegate directly to these
  # callbacks as well as constructing providers through new/1.
  def normalize_state(opts) when is_list(opts), do: build_state(opts)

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

  @doc "Lists available models within the configured provider and credential scope."
  @spec discover_models(state :: State.t(), opts :: keyword()) :: [String.t()]
  def discover_models(%State{api_keys: keys} = state, opts) when is_map(keys) do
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

  def discover_models(%State{api_key_provider: provider} = state, opts)
      when is_binary(provider) do
    query_opts = Keyword.merge(state.options, opts)

    if requested_provider?(query_opts, provider),
      do: discover_provider(state, opts, provider),
      else: []
  end

  def discover_models(%State{options: options} = state, opts) do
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

  @doc "Filters explicitly named models by scope, requirements and usable transport."
  @spec configured_models(state :: State.t(), options :: keyword()) :: [String.t()]
  def configured_models(state, options) do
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
         {:error, :not_found} <- LLMDB.model({atom, id}) do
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

  @doc "Applies the base URL override for the selected provider."
  @spec endpoint_options(state :: State.t(), provider :: String.t() | nil) :: keyword()
  def endpoint_options(%State{options: options, base_urls: urls}, provider) do
    case Map.fetch(urls, provider) do
      {:ok, url} -> Keyword.put_new(options, :base_url, url)
      :error -> options
    end
  end

  @doc "Combines the endpoint and scoped credentials for one resolved model."
  @spec options_for_model(state :: State.t(), model :: LLMDB.Model.t()) ::
          {:ok, keyword()} | {:error, term()}
  def options_for_model(state, model) do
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
  @doc "Checks whether a key lookup can determine this provider's availability before a request."
  @spec api_key_preflight?(provider :: atom()) :: boolean()
  def api_key_preflight?(:google_vertex), do: false
  def api_key_preflight?(provider), do: provider_has_key_setting?(provider)

  @doc "Reports an absent logical provider key when preflight is supported."
  @spec check_key(model :: LLMDB.Model.t(), opts :: keyword()) :: :ok | {:error, term()}
  def check_key(model, opts) do
    with true <- api_key_preflight?(model.provider),
         {:error, hint} <- ReqLLM.Keys.get(model, opts) do
      {:error, {:missing_api_key, model.provider, hint}}
    else
      _otherwise -> :ok
    end
  end

  @doc "Checks the transport credential separately from the logical provider key."
  @spec check_route_key(model :: LLMDB.Model.t(), options :: keyword()) :: :ok | {:error, term()}
  def check_route_key(model, options) do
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

  @doc "Looks up the route credential and reports failures against the logical provider."
  @spec route_api_key(
          logical_provider_or_model :: atom() | LLMDB.Model.t(),
          route :: keyword(),
          options :: keyword()
        ) :: {:ok, String.t()} | {:error, term()}
  def route_api_key(logical_provider_or_model, route, options) do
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

  @doc "Adds tracing, drops adapter fields and normalizes the requested reasoning effort."
  @spec request_options(options :: keyword()) :: keyword()
  def request_options(options) do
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
end
