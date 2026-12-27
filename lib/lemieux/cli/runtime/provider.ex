defmodule Lemieux.CLI.Runtime.Provider do
  @moduledoc false

  alias Lemieux.CLI.CodexProvider
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Extensions, as: LoadedExtensions
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.ProviderMux
  alias Lemieux.CLI.Routes
  alias Lemieux.Ixway
  alias Lemieux.ModelCatalog
  alias Lemieux.ModelSpec
  alias Lemieux.Provider
  alias Lemieux.Providers.ReqLLM, as: ReqLLMProvider

  # The library names the variable it reads the gateway key from. This host
  # also reads it from its config file, and the person most likely to meet
  # this error left an empty placeholder there (issue #3), so the sentence
  # says where the key goes in both.
  @ixway_key_needed "Ixway requires a gateway model key: set IXWAY_API_KEY, or save it as " <>
                      "ixway.api_key in the lmx config file."

  @doc "Checks that a direct provider can reach the requested model before starting a session."
  @spec reachable(opts :: keyword(), provider :: Provider.t(), model :: String.t()) ::
          :ok | {:error, term()}
  def reachable(opts, provider, model) when is_list(opts) and is_binary(model) do
    connection = connection(provider, model)

    if Keyword.has_key?(opts, :provider) or ReqLLMProvider.route(connection) != nil do
      :ok
    else
      case Provider.validate_model(connection, model, []) do
        {:error, {:unknown_model, _spec, :unknown_provider}} -> {:error, unreachable(model)}
        {:error, {:unknown_model, _spec, :unsupported_chat_transport}} = error -> error
        _served_or_refused_on_its_own_path -> :ok
      end
    end
  end

  @doc "Readies the route for `model` and resolves route defaults when applicable."
  @spec prepare(provider :: Provider.t(), model :: String.t()) ::
          {:ok, Provider.t(), String.t()} | {:error, term()}
  def prepare({ProviderMux, _state} = provider, model),
    do: provider |> ProviderMux.prepare(model) |> named_key()

  def prepare(provider, model),
    do: provider |> ReqLLMProvider.prepare(model) |> named_key()

  @doc "Registers model routes for the invocation into `opts` unless already provided."
  @spec with_routes(options :: Options.t(), opts :: keyword()) ::
          {:ok, keyword()} | {:error, String.t()}
  def with_routes(%Options{} = options, opts) when is_list(opts) do
    if Keyword.has_key?(opts, :provider) or Keyword.has_key?(opts, :routes) do
      {:ok, opts}
    else
      with {:ok, loaded} <- loaded(options, opts),
           {:ok, routes} <- routes(options, opts, loaded) do
        {:ok, opts |> Keyword.put(:routes, routes) |> Keyword.put(:loaded_extensions, loaded)}
      end
    end
  end

  @doc "Returns true when `model` targets a route registered in `opts`."
  @spec route?(opts :: keyword(), model :: String.t() | nil) :: boolean()
  def route?(opts, model) when is_list(opts),
    do: Routes.registered?(Keyword.get(opts, :routes, []), ModelSpec.provider(model))

  @doc "Returns the registered routes for `options`, reusing any routes already in `opts`."
  @spec routes(options :: Options.t(), opts :: keyword(), loaded :: [LoadedExtensions.loaded()]) ::
          {:ok, Routes.t()} | {:error, String.t()}
  def routes(%Options{} = options, opts, loaded) when is_list(opts) and is_list(loaded) do
    cond do
      Keyword.has_key?(opts, :routes) ->
        {:ok, Keyword.fetch!(opts, :routes)}

      Keyword.has_key?(opts, :provider) ->
        {:ok, []}

      true ->
        with {:ok, routes} <- Routes.register(options, loaded),
             :ok <- Routes.selected(options, routes),
             do: {:ok, routes}
    end
  end

  @doc "Loads selected user extensions once, reusing `:loaded_extensions` from `opts`."
  @spec loaded(options :: Options.t(), opts :: keyword()) ::
          {:ok, [LoadedExtensions.loaded()]} | {:error, String.t()}
  def loaded(%Options{extensions: []}, _opts), do: {:ok, []}

  def loaded(%Options{extensions: selections} = options, opts) when is_list(opts) do
    case Keyword.fetch(opts, :loaded_extensions) do
      {:ok, loaded} ->
        {:ok, loaded}

      :error ->
        LoadedExtensions.load_all(selections,
          config_path: Config.path(options.config),
          root: Keyword.get_lazy(opts, :extensions_dir, &LoadedExtensions.default_root/0),
          # Rebuilding a bundle must not reset the person's configured options.
          options: Config.get(options.config, "extension_options", %{}),
          startup_step: opts[:startup_step]
        )
    end
  end

  @doc "Builds the default CLI provider from environment and personal configuration."
  @spec provider() :: Provider.t()
  def provider do
    case Options.parse([]) do
      {:ok, options} -> provider(options)
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  @doc "Builds the CLI provider for `options`, loading its routes."
  @spec provider(options :: Options.t()) :: Provider.t()
  def provider(%Options{} = options) do
    with {:ok, loaded} <- loaded(options, []),
         {:ok, routes} <- routes(options, [], loaded) do
      provider(options, routes)
    else
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  @doc "Builds the CLI provider for `options` and the given registered `routes`."
  @spec provider(options :: Options.t(), routes :: Routes.t()) :: Provider.t()
  def provider(%Options{} = options, routes) when is_list(routes) do
    cond do
      is_binary(options.ixway) -> sole(routes, "ixway", options)
      is_binary(options.host.route) -> sole(routes, options.host.route, options)
      routes == [] -> direct_provider(options)
      true -> ProviderMux.new(routes, direct_provider(options))
    end
  end

  @doc "Builds the TUI connection with built-in routes."
  @spec tui_provider(options :: Options.t()) :: Provider.t()
  def tui_provider(%Options{} = options), do: tui_provider(options, Routes.builtin(options))

  @doc "Builds the TUI connection combining direct providers and registered routes."
  @spec tui_provider(options :: Options.t(), routes :: Routes.t()) :: Provider.t()
  def tui_provider(%Options{} = options, routes) when is_list(routes) do
    direct = direct_provider(options)

    case {routes, shadowed_providers(options.config)} do
      {[], []} ->
        direct

      {routes, blocked} ->
        ProviderMux.new(Routes.for_picker(routes, options.model), direct,
          blocked_providers: blocked
        )
    end
  end

  @doc "Readies the route for `model` on a TUI connection."
  @spec discover_tui_provider(provider :: Provider.t(), model :: String.t()) ::
          {:ok, Provider.t()} | {:error, term()}
  def discover_tui_provider({ProviderMux, _state} = provider, model) when is_binary(model),
    do: provider |> ProviderMux.ready(ModelSpec.provider(model)) |> named_key()

  def discover_tui_provider(provider, model) when is_binary(model),
    do: provider |> ReqLLMProvider.ready() |> named_key()

  @doc "Readies every registered route of a TUI connection."
  @spec discover_tui_provider(provider :: Provider.t()) ::
          {:ok, Provider.t()} | {:error, term()}
  def discover_tui_provider({ProviderMux, _state} = provider),
    do: provider |> ProviderMux.discover() |> named_key()

  def discover_tui_provider(provider), do: {:ok, provider}

  defp connection({ProviderMux, _state} = provider, model), do: ProviderMux.child(provider, model)
  defp connection(provider, _model), do: provider

  defp unreachable(model) do
    provider = ModelSpec.provider(model)

    "#{model} names #{provider}, which is not a provider lmx knows and not a model route a " <>
      "loaded extension registers: if an extension registers #{provider}, select it " <>
      "(--extension NAME, --extension-dir PATH or the config file's \"extensions\"); " <>
      "otherwise choose another model with --model"
  end

  defp named_key({:error, %Ixway.Error{reason: :api_key_required}}),
    do: {:error, @ixway_key_needed}

  defp named_key({:error, {:no_default_model, name}}),
    do:
      {:error,
       "#{name}:@default asks for the #{name} route's default model, and it advertises " <>
         "none: choose one of its models with --model #{name}:ID"}

  defp named_key({:error, {:default_model_outside_route, name, model}}),
    do:
      {:error,
       "the #{name} route advertised #{model} as its default, which is not one of its own " <>
         "models; a route's default must be #{name}:ID"}

  defp named_key(result), do: result

  # `Routes.selected/2` has already refused a `--router NAME` nobody
  # registered where a host prepares; Ixway is built on the spot for a
  # caller that passed a list without it.
  defp sole(routes, name, options) do
    case Routes.fetch(routes, name) do
      {:ok, provider} -> provider
      :error when name == "ixway" -> Routes.ixway(options)
      :error -> raise ArgumentError, Routes.unregistered(name, routes)
    end
  end

  # Several ReqLLM logical providers can read one environment variable. A
  # person who saved a key under one name has selected that route, not every
  # other API sharing the variable (the three Z.AI routes do this today).
  # Unrelated ambient credentials remain discoverable in the TUI.
  # A saved vLLM key is independent of the shared OPENAI_API_KEY fallback.
  defp shadowed_providers(config) do
    configured = config |> Config.api_keys() |> Map.keys() |> MapSet.new()
    providers = ReqLLM.Providers.list()

    selected_envs =
      providers
      |> Enum.filter(&(&1 != :vllm and MapSet.member?(configured, Atom.to_string(&1))))
      |> Enum.map(&ReqLLM.Providers.get_env_key/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    providers
    |> Enum.reject(&MapSet.member?(configured, Atom.to_string(&1)))
    |> Enum.filter(fn provider ->
      case ReqLLM.Providers.get_env_key(provider) do
        nil -> false
        env -> MapSet.member?(selected_envs, env)
      end
    end)
    |> Enum.map(&Atom.to_string/1)
  end

  defp direct_provider(%Options{} = options) do
    # Keep the command router usable from `mix run` and other callers that did
    # not boot dependencies. In the release this is already started and the
    # call is harmless.
    {:ok, _started} = Application.ensure_all_started(:req_llm)

    # One provider instance survives `/model` and `/provider` changes, so the timeout
    # policy goes on the host instance rather than being chosen from the startup
    # model — otherwise a session opened on Anthropic silently regains req_llm's
    # 30-second transport timeout after switching to local Ollama. Semantic
    # inactivity stays bounded while transport inactivity is allowed during long cold
    # loads, prefill and reasoning.
    keys = Config.api_keys(options.config)

    []
    |> maybe_put(:base_url, options.base_url)
    |> Keyword.put(:base_urls, Config.provider_base_urls(options.config))
    |> Keyword.put(
      :configured_models,
      options.config |> Config.preferred_models() |> Map.values()
    )
    |> Keyword.put(:discover_context_window, Config.provider_context_discovery(options.config))
    |> maybe_put(:api_key_defaults, if(map_size(keys) == 0, do: nil, else: keys))
    |> Keyword.merge(
      ModelCatalog.provider_options() ++
        [receive_timeout: :infinity, stream_idle_timeout: :timer.minutes(5)]
    )
    |> Keyword.put(:prompt_caching, Options.prompt_caching(options))
    |> ReqLLMProvider.new()
    |> then(fn provider ->
      if Config.personal?(options.config),
        do: CodexProvider.wrap(provider),
        else: provider
    end)
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
