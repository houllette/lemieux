defmodule Lemieux.CLI.Browser.Settings do
  @moduledoc false

  alias Lemieux.CLI.Browser.Install
  alias Lemieux.CLI.Config
  alias Lemieux.Extensions.Browser
  alias Lemieux.Tool

  @keys ~w(engine origins input render auto_install viewport max_steps timeout_ms lifetime_ms)
  @flags [
    :browser,
    :browser_origin,
    :browser_input,
    :browser_executable,
    :browser_render,
    :browser_install
  ]
  @engines %{"blood" => :blood, "chromium" => :chromium}

  @doc "Checks that personal browser settings use known keys and a valid set of grants."
  @spec valid?(settings :: term()) :: boolean()
  def valid?(settings) when is_map(settings) do
    Map.keys(Map.drop(settings, @keys)) == [] and
      is_boolean(Map.get(settings, "auto_install", true)) and
      match?({:ok, _}, Browser.init(parse(settings, [])))
  end

  def valid?(_settings), do: false

  @doc "Validates a named browser check against its personal settings before any CLI overrides."
  @spec validate_check(settings :: map()) :: :ok | {:error, String.t()}
  def validate_check(
        %{"verify" => %{"browser" => %{"name" => name, "plan" => plan}} = verify} = settings
      ) do
    options = parse(Map.get(settings, "browser", %{}), [])

    if Browser.Verification.valid?({name, plan, options}, Map.get(verify, "command", :auto)),
      do: :ok,
      else:
        {:error,
         "Invalid verify.browser plan. Check the browser scope and choose one verification method."}
  end

  def validate_check(_settings), do: :ok

  @doc "Validates browser overrides before a command can start a browser."
  @spec validate(flags :: keyword(), config :: Config.t()) :: :ok | {:error, String.t()}
  def validate(flags, config) do
    case Keyword.take(flags, @flags) do
      [] -> :ok
      [browser: "none"] -> :ok
      _ -> validate_requested(parse(Config.get(config, "browser", %{}), flags))
    end
  end

  defp validate_requested(opts) do
    cond do
      opts[:engine] == nil ->
        {:error, "--browser expects blood, chromium or none (none takes no browser options)"}

      opts[:executable] && Path.type(opts[:executable]) != :absolute ->
        {:error, "--browser-executable requires an absolute path"}

      true ->
        with {:ok, _} <- Browser.init(opts), do: :ok
    end
  end

  @doc "Reports whether the standard lmx browser is enabled."
  @spec enabled?(options :: map()) :: boolean()
  def enabled?(options) do
    options.given[:browser] != "none" and
      "browser" not in Config.get(options.config, "disabled_extensions", [])
  end

  @doc "Projects effective preferences for the editor without executable paths or installer functions."
  @spec preferences(options :: map()) :: map()
  def preferences(options) do
    settings = Config.get(options.config, "browser", %{})
    flags = options.given
    values = parse(settings, if(flags[:browser] == "none", do: [], else: flags))

    settings
    |> Map.merge(%{
      "engine" => to_string(values[:engine]),
      "input" => values[:input],
      "render" => values[:render],
      "auto_install" =>
        Keyword.get(flags, :browser_install, Map.get(settings, "auto_install", true))
    })
    |> then(fn settings ->
      case values[:origins] do
        :public -> Map.delete(settings, "origins")
        origins -> Map.put(settings, "origins", origins)
      end
    end)
  end

  @doc "Replaces browser flags with an explicit user choice. A trusted path belongs to one engine."
  @spec select(options :: map(), enabled :: boolean(), settings :: map()) :: map()
  def select(options, enabled, settings) do
    given = Keyword.drop(options.given, @flags)
    path = options.given[:browser_executable]

    given =
      if path && preferences(options)["engine"] == settings["engine"],
        do: Keyword.put(given, :browser_executable, path),
        else: given

    config = options.config
    updated = put_preferences(config.settings, enabled, settings)
    %{options | given: given, config: %{config | settings: updated}}
  end

  @doc "Changes only browser preferences and the browser entry in disabled_extensions."
  @spec put_preferences(config :: map(), enabled :: boolean(), settings :: map()) :: map()
  def put_preferences(config, enabled, settings) do
    others = Enum.reject(Map.get(config, "disabled_extensions", []), &(&1 == "browser"))
    config = Map.put(config, "browser", settings)

    case if(enabled, do: others, else: others ++ ["browser"]) do
      [] -> Map.delete(config, "disabled_extensions")
      disabled -> Map.put(config, "disabled_extensions", disabled)
    end
  end

  @doc "Equips standard sessions without widening a host catalog, a profile or a restricted resume."
  @spec spec(options :: map(), restricted? :: boolean(), host :: keyword(), context :: map()) ::
          {module(), keyword()} | nil
  def spec(options, false, host, context) do
    if enabled?(options) and eligible?(options, host, context),
      do: {Browser, options(options, host)}
  end

  def spec(_options, true, _host, _context), do: nil

  defp eligible?(options, host, context) do
    # Negative switches and a preference like "auto_install": false are
    # restrictions. Neither should make a previously absent tool appear.
    selected = Keyword.take(options.given, [:browser, :browser_origin, :browser_executable]) != []
    settings = Config.get(options.config, "browser", %{})

    active =
      context.new? or get_in(context.recorded, ["harness_assembly", "public_browser"]) == true

    selected or
      (not Keyword.has_key?(host, :tools) and (active or Map.has_key?(settings, "origins")))
  end

  @doc "Reports if the assembled catalog offers public navigation."
  @spec public_catalog?(tools :: [Tool.t()]) :: boolean()
  def public_catalog?(tools) do
    match?(
      {:ok, %Browser.Actions{config: %{origins: :public, driver: nil}}},
      Tool.fetch(tools, "browser_open")
    )
  end

  @doc "Combines current grants, the host environment and the managed executable path."
  @spec options(options :: map(), host :: keyword()) :: keyword()
  def options(options, host \\ []) do
    dir = options.host.state_dir
    settings = Config.get(options.config, "browser", %{})
    flags = if options.given[:browser] == "none", do: [], else: options.given
    opts = parse(settings, flags)

    install =
      Keyword.get(options.given, :browser_install, Map.get(settings, "auto_install", true))

    # Like web_fetch and MCP, the local browser is a separately authorized
    # host process alongside the default command sandbox. An explicit sandbox
    # or custom environment is never silently changed into a local launch.
    implicit =
      not Keyword.has_key?(host, :environment) and is_nil(options.host.sandbox) and
        is_nil(Config.get(options.config, "sandbox"))

    opts
    |> Keyword.put(:local_process, implicit)
    |> Keyword.put(:artifacts_dir, if(dir, do: Path.join(dir, "browser-evidence")))
    |> executable(options.given[:browser_executable], dir, install)
  end

  defp parse(settings, flags) do
    origins = Keyword.get_values(flags, :browser_origin)
    engine = flags[:browser] || Map.get(settings, "engine", "blood")

    # Changing the origin list starts a new grant. Input and rendering for a
    # personal app must not follow a command-line override to another site.
    grants = if origins == [], do: settings, else: %{}
    scope = if origins == [], do: Map.get(settings, "origins", :public), else: origins

    base = [
      engine: Map.get(@engines, engine),
      origins: scope,
      input: Keyword.get(flags, :browser_input, Map.get(grants, "input", scope == :public)),
      render: Keyword.get(flags, :browser_render, Map.get(grants, "render", scope == :public)),
      executable: flags[:browser_executable],
      viewport: viewport(Map.get(settings, "viewport", [1280, 900]))
    ]

    for name <- [:max_steps, :timeout_ms, :lifetime_ms], reduce: base do
      opts ->
        case Map.fetch(settings, Atom.to_string(name)) do
          {:ok, value} -> Keyword.put(opts, name, value)
          :error -> opts
        end
    end
  end

  defp viewport([w, h]), do: {w, h}
  defp viewport(_other), do: nil

  defp executable(opts, nil, dir, install) do
    case {opts[:engine], Install.asset(dir)} do
      {:blood, {:ok, asset}} ->
        Keyword.merge(opts,
          executable: asset.executable,
          sha256: asset.sha256,
          provision: installer(install, dir)
        )

      # A default engine cannot implicitly trust a binary found on PATH in
      # a stateless invocation or on an unsupported platform.
      {:blood, _} ->
        Keyword.put(opts, :executable, :unavailable)

      _ ->
        opts
    end
  end

  defp executable(opts, _, _, _), do: opts

  defp installer(true, dir), do: fn -> Install.install(dir) end
  defp installer(false, _dir), do: nil
end
