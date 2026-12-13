defmodule Lemieux.CLI.Routes do
  @moduledoc """
  The model routes one `lmx` invocation can send requests through, by name.

  A route (`Lemieux.Provider.Route`) owns a catalogue and a destination; this
  is the host's list of them. `Lemieux.Ixway` registers as `ixway`
  when `--ixway`, `LMX_IXWAY_URL` or the config
  file's `ixway` section configures it. `providers.codex_pooler` adds
  `Lemieux.CodexPooler` under its own name. Every extension `lmx` loaded
  that offers routes (`Lemieux.Extension.Routes`) has them registered after
  the built-in routes, in loading order. All use the same path.
  `Lemieux.CLI.Runtime` wraps each in the adapter with this host's timeouts,
  `Lemieux.CLI.ProviderMux` dispatches a session's requests to one by the
  model's name, `Lemieux.Providers.ReqLLM.prepare/2` resolves `NAME:@default`
  and checks the start model on it, and the terminal UI's `/provider` and
  `/model` list its models beside the direct providers'. Before this module
  the CLI did each of those for Ixway by module name, and a second route
  would have meant a second copy of each.

  ## What stays the host's

  Where a session's requests go is this host's authority, not the
  harness's (`Lemieux.Harness` says why), so an extension *offers* a route
  and this module decides whether it is registered: a valid name that is not
  one of `req_llm`'s providers, a built-in route or already taken, and a
  module that implements the route behaviour. The adapter around it is built
  here, with the same `receive_timeout` and `stream_idle_timeout` the direct
  connection gets, so an extension cannot hand the host a provider of its
  own making and inference keeps going through `req_llm`. Credentials stay
  in the route's state: nothing here reads them, and the provenance a
  transcript records of a loaded extension names the module and nothing of
  its state (`Lemieux.CLI.Extensions`).

  ## Refusals

  Every problem here stops the start in a sentence naming the extension and
  the route — a `routes/1` that returned an error (a credential the route
  needs is not set), a route with a malformed name or a module that is not a
  route, a name that would shadow a direct provider or another route, and
  `--router NAME` naming a route nobody registered. A session that quietly
  went to the direct provider in any of these cases would be the silent
  fallback a route exists to rule out.
  """

  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Extensions, as: LoadedExtensions
  alias Lemieux.CLI.Options
  alias Lemieux.CodexPooler
  alias Lemieux.Extension.Routes, as: Offered
  alias Lemieux.Ixway
  alias Lemieux.ModelCatalog
  alias Lemieux.Providers.ReqLLM, as: Adapter

  @typedoc "Registered routes in order: each name with the routed connection that serves it."
  @type t :: [{String.t(), Lemieux.Provider.t()}]

  # One provider instance survives `/model` and `/provider` changes, so the
  # timeout policy goes on the connection rather than being chosen from the
  # startup model; the direct connection in `Lemieux.CLI.Runtime` says why
  # these two values.
  @adapter_options [receive_timeout: :infinity, stream_idle_timeout: :timer.minutes(5)]

  @reserved %{"ixway" => Ixway, "codex_pooler" => CodexPooler}

  @doc "Whether this name belongs to a shipped route even when it is unconfigured."
  @spec builtin_name?(name :: String.t() | nil) :: boolean()
  def builtin_name?(name), do: Map.has_key?(@reserved, name)

  @doc "The built-in routes configured for this invocation, without discovery."
  @spec builtin(options :: Options.t()) :: t()
  def builtin(%Options{} = options) do
    routes = if options.ixway, do: [{"ixway", ixway(options)}], else: []

    case Config.get(options.config, "providers", %{})["codex_pooler"] do
      nil ->
        routes

      pool ->
        {:ok, _started} = Application.ensure_all_started(:req_llm)
        key = System.get_env("CODEX_POOLER_API_KEY") || pool["api_key"]
        connection = [base_url: pool["base_url"], api_key: key]
        routes ++ [{"codex_pooler", CodexPooler.provider(connection, adapter_options(options))}]
    end
  end

  @doc """
  Loads the pool catalogue once in the screen's provider discovery task
  when opening on a different model. Otherwise every synchronous session
  query for picker choices would wait on the pool, even on other providers.
  Leave an unreachable pool out of this picker. Starting on the pool goes
  through ordinary route preparation so failures reach the user.
  """
  @spec for_picker(routes :: t(), model :: String.t()) :: t()
  def for_picker(routes, "codex_pooler:" <> _id), do: routes

  def for_picker(routes, _model) do
    Enum.flat_map(routes, fn
      {"codex_pooler", provider} ->
        case Adapter.ready(provider) do
          {:ok, ready} -> [{"codex_pooler", ready}]
          {:error, _reason} -> []
        end

      other ->
        [other]
    end)
  end

  @doc """
  The Ixway connection the options describe, routed through this host's
  adapter: the instance from `--ixway`/`LMX_IXWAY_URL`/the file, the key from
  `IXWAY_API_KEY` or the file's `ixway.api_key`, and the file's routing
  headers.
  """
  @spec ixway(options :: Options.t()) :: Lemieux.Provider.t()
  def ixway(%Options{ixway: endpoint} = options) when is_binary(endpoint) do
    {:ok, _started} = Application.ensure_all_started(:req_llm)
    ixway = Config.get(options.config, "ixway", %{})

    Ixway.provider(
      [
        endpoint: endpoint,
        api_key: System.get_env("IXWAY_API_KEY") || ixway["api_key"],
        headers: ixway |> Map.get("headers", %{}) |> Map.to_list()
      ],
      adapter_options(options)
    )
  end

  @doc """
  Registers the shipped routes and then every route the loaded extensions
  offer, in order; the first problem stops the list with its sentence.
  """
  @spec register(options :: Options.t(), loaded :: [LoadedExtensions.loaded()]) ::
          {:ok, t()} | {:error, String.t()}
  def register(%Options{} = options, loaded) when is_list(loaded) do
    builtin = builtin(options)

    loaded
    |> Enum.reduce_while({:ok, builtin, %{}}, fn
      %{routes: nil}, acc ->
        {:cont, acc}

      %{routes: {module, opts}, provenance: provenance}, {:ok, routes, sources} ->
        source = "extension #{provenance["name"]} (#{inspect(module)})"

        case offered(module, opts, source) do
          {:ok, registrations} -> admit(registrations, source, routes, sources, options)
          {:error, _message} = error -> {:halt, error}
        end
    end)
    |> case do
      {:ok, routes, _sources} -> {:ok, routes}
      {:error, _message} = error -> error
    end
  end

  @doc "The registered names, in order."
  @spec names(routes :: t()) :: [String.t()]
  def names(routes) when is_list(routes), do: Enum.map(routes, &elem(&1, 0))

  @doc "Whether a route named `name` is registered."
  @spec registered?(routes :: t(), name :: String.t() | nil) :: boolean()
  def registered?(routes, name) when is_list(routes) and is_binary(name),
    do: List.keymember?(routes, name, 0)

  def registered?(_routes, nil), do: false

  @doc "The connection registered under `name`."
  @spec fetch(routes :: t(), name :: String.t()) :: {:ok, Lemieux.Provider.t()} | :error
  def fetch(routes, name) when is_list(routes) and is_binary(name) do
    case List.keyfind(routes, name, 0) do
      {^name, provider} -> {:ok, provider}
      nil -> :error
    end
  end

  @doc """
  Checks that the route `--router`/`LMX_ROUTER` selected, when it named one
  rather than `direct` or `ixway`, is registered.
  """
  @spec selected(options :: Options.t(), routes :: t()) :: :ok | {:error, String.t()}
  def selected(%Options{host: %{route: nil}}, _routes), do: :ok

  def selected(%Options{host: %{route: name}}, routes) do
    if registered?(routes, name), do: :ok, else: {:error, unregistered(name, routes)}
  end

  @doc "The sentence for a `--router NAME` that names no registered route, and what would register one."
  @spec unregistered(name :: String.t(), routes :: t()) :: String.t()
  def unregistered("codex_pooler", _routes),
    do:
      "Configure providers.codex_pooler.base_url and a pool key (CODEX_POOLER_API_KEY or providers.codex_pooler.api_key)."

  def unregistered(name, routes) when is_binary(name) and is_list(routes) do
    "no model route named #{name} is registered: --router/LMX_ROUTER takes direct, ixway, codex_pooler " <>
      "or the name of a route an extension registers (one that exports routes/1, selected " <>
      "with --extension NAME, --extension-dir PATH or the config file's \"extensions\")" <>
      known(routes)
  end

  defp known([]), do: "; no loaded extension registers one"
  defp known(routes), do: "; registered: #{Enum.join(names(routes), ", ")}"

  defp offered(module, opts, source) do
    case module.routes(opts) do
      {:ok, registrations} ->
        case Offered.validate(registrations) do
          :ok -> {:ok, registrations}
          {:error, problem} -> {:error, "#{source} offers routes lmx cannot register: #{problem}"}
        end

      {:error, reason} ->
        {:error, "#{source} could not build its routes: #{describe(reason)}"}

      other ->
        {:error,
         "#{source}: routes/1 must return {:ok, [routes]} or {:error, reason}, got " <>
           Offered.shape(other)}
    end
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(%{__exception__: true} = exception), do: Exception.message(exception)
  defp describe(reason), do: inspect(reason)

  defp adapter_options(options),
    do: Keyword.put(@adapter_options, :prompt_caching, Options.prompt_caching(options))

  defp admit([], _source, routes, sources, _options), do: {:cont, {:ok, routes, sources}}

  defp admit([%{name: name, route: route} | rest], source, routes, sources, options) do
    cond do
      builtin_name?(name) ->
        {:halt,
         {:error,
          "#{source} offers a route named #{name}, which belongs to #{inspect(@reserved[name])}; give the route a name of its own"}}

      Map.has_key?(sources, name) ->
        {:halt,
         {:error,
          "#{source} offers a route named #{name}, which #{sources[name]} already registered; " <>
            "every route needs its own name"}}

      direct_name?(name) ->
        {:halt,
         {:error,
          "#{source} offers a route named #{name}, which would shadow the direct #{name} " <>
            "provider; a route needs a name of its own"}}

      true ->
        provider = Adapter.new([route: route] ++ adapter_options(options))
        admit(rest, source, routes ++ [{name, provider}], Map.put(sources, name, source), options)
    end
  end

  # The names the direct connection answers for: req_llm's providers, and
  # the transport aliases this library adds in front of them (`ollama_cloud`,
  # `Lemieux.ModelCatalog`). A route under either name would be found first
  # by `Lemieux.CLI.ProviderMux` and take every request a resumed transcript
  # recorded for the direct provider.
  defp direct_name?(name) do
    {:ok, _started} = Application.ensure_all_started(:req_llm)
    aliases = ModelCatalog.provider_options() |> Keyword.get(:transport_routes, %{}) |> Map.keys()
    name in aliases or Enum.any?(ReqLLM.Providers.list(), &(Atom.to_string(&1) == name))
  end
end
