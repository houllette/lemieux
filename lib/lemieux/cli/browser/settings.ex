defmodule Lemieux.CLI.Browser.Settings do
  @moduledoc false

  alias Lemieux.CLI.Browser.Install
  alias Lemieux.CLI.Config
  alias Lemieux.Extensions.Browser

  @keys ~w(engine origins input render viewport max_steps timeout_ms lifetime_ms)
  @flags [:browser, :browser_origin, :browser_input, :browser_executable, :browser_render]
  @engines %{"blood" => :blood, "chromium" => :chromium}

  @doc "Checks that personal browser settings use known keys and a valid set of grants."
  @spec valid?(settings :: term()) :: boolean()
  def valid?(settings) when is_map(settings) do
    Map.keys(Map.drop(settings, @keys)) == [] and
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
         "Invalid verify.browser plan. Configure browser origins and choose one verification method."}
  end

  def validate_check(_settings), do: :ok

  @doc "Checks the effective flags and permits setup commands to run before an app is configured."
  @spec validate(flags :: keyword(), config :: Config.t(), command :: atom() | nil) ::
          :ok | {:error, String.t()}
  def validate(flags, config, command) do
    cond do
      flags[:browser] == "none" and length(Keyword.take(flags, @flags)) == 1 ->
        :ok

      not requested?(flags, config) ->
        :ok

      true ->
        validate_requested(parse(Config.get(config, "browser", %{}), flags), command)
    end
  end

  defp validate_requested(opts, command) do
    cond do
      opts[:engine] == nil ->
        {:error, "--browser expects blood, chromium or none"}

      opts[:executable] && Path.type(opts[:executable]) != :absolute ->
        {:error, "--browser-executable requires an absolute path"}

      opts[:origins] == [] and command == :browser ->
        :ok

      opts[:origins] == [] ->
        {:error, "set --browser-origin to an exact application origin"}

      true ->
        validate_browser(opts)
    end
  end

  defp validate_browser(opts) do
    with {:ok, _} <- Browser.init(opts), do: :ok
  end

  @doc "Reports whether browser access was requested and has not been disabled."
  @spec enabled?(options :: map()) :: boolean()
  def enabled?(options) do
    requested?(options.given, options.config) and options.given[:browser] != "none" and
      "browser" not in Config.get(options.config, "disabled_extensions", [])
  end

  defp requested?(flags, config),
    do: Keyword.take(flags, @flags) != [] or not is_nil(Config.get(config, "browser"))

  @doc "Builds the optional coding extension, leaving restricted tool catalogs intact."
  @spec spec(options :: map(), restricted? :: boolean(), host :: keyword()) ::
          {module(), keyword()} | nil
  def spec(options, false, host) do
    if enabled?(options), do: {Browser, options(options, host)}
  end

  def spec(_options, true, _host), do: nil

  @doc "Combines current grants, the host environment and the managed executable path."
  @spec options(options :: map(), host :: keyword()) :: keyword()
  def options(options, host \\ []) do
    dir = options.host.state_dir
    opts = parse(Config.get(options.config, "browser", %{}), options.given)
    # Like web_fetch and MCP, the local browser is a separately authorized
    # host process alongside the default command sandbox. An explicit sandbox
    # or custom environment is never silently changed into a local launch.
    implicit =
      not Keyword.has_key?(host, :environment) and is_nil(options.host.sandbox) and
        is_nil(Config.get(options.config, "sandbox"))

    opts
    |> Keyword.put(:local_process, implicit)
    |> Keyword.put(:artifacts_dir, if(dir, do: Path.join(dir, "browser-evidence")))
    |> executable(options.given[:browser_executable], dir)
  end

  defp parse(settings, flags) do
    origins = Keyword.get_values(flags, :browser_origin)
    engine = flags[:browser] || Map.get(settings, "engine", "blood")

    # Changing the origin list starts a new grant. Input and rendering for a
    # personal app must not follow a command-line override to another site.
    grants = if origins == [], do: settings, else: %{}

    base = [
      engine: Map.get(@engines, engine),
      origins: if(origins == [], do: Map.get(settings, "origins", []), else: origins),
      input: Keyword.get(flags, :browser_input, Map.get(grants, "input", false)),
      render: Keyword.get(flags, :browser_render, Map.get(grants, "render", false)),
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

  defp executable(opts, nil, dir) do
    with :blood <- opts[:engine], {:ok, asset} <- Install.asset(dir) do
      Keyword.merge(opts, executable: asset.executable, sha256: asset.sha256)
    else
      _ -> opts
    end
  end

  defp executable(opts, _, _), do: opts
end
