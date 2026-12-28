defmodule Lemieux.CLI.Browser.Controls do
  @moduledoc """
  Changes the standard CLI's browser while keeping the running session.

  There are three distinct inputs. The personal file is the baseline for
  detecting concurrent edits. The launch flags and saved defaults determine
  the next session. The equipped tools determine whether this session can
  browse, since a resume can deliberately lack a grant. Only an explicit save
  changes the first two. Neither the editor nor a transcript supplies an
  executable path or substitutes a driver for an embedded host.
  """

  alias Lemieux.CLI.Browser.Settings
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Config.Validation
  alias Lemieux.CLI.ConfigReload
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime.Recipe
  alias Lemieux.Contribution
  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Browser.{Actions, Fetch, Owner, Status}
  alias Lemieux.Extensions.Verify
  alias Lemieux.Harness
  alias Lemieux.Session
  alias Lemieux.Session.ToolSet
  alias Lemieux.Tool

  @type choice :: %{enabled: boolean(), settings: map()}

  @doc "Makes personal browser controls available only on the CLI's ordinary coding catalog."
  @spec new(
          options :: Options.t(),
          opts :: keyword(),
          standard :: [Tool.t()],
          callbacks :: function()
        ) ::
          map() | nil
  def new(options, opts, standard, callbacks) do
    unless restricted?(options, opts) do
      dir = Keyword.get(opts, :state_dir, options.host.state_dir)
      options = put_in(options.host.state_dir, dir)
      settings = Settings.preferences(options)

      %{
        path: Config.path(options.config),
        baseline: stored(options.config.settings),
        defaults: %{settings: settings, config: current(standard)},
        active: settings,
        custom_engine: if(options.given[:browser_executable], do: settings["engine"]),
        configure: fn choice ->
          selected = Settings.select(options, choice.enabled, choice.settings)
          spec = if choice.enabled, do: {Browser, Settings.options(selected, opts)}
          {selected, spec}
        end,
        callbacks: callbacks
      }
    end
  end

  defp restricted?(options, opts) do
    Enum.any?([:profile, :tools, :harness, :tool_profile], &Keyword.has_key?(opts, &1)) or
      Keyword.get(opts, :extensions, []) != [] or
      options.extension_profile != nil or options.build_ext or options.given[:agent] != nil
  end

  @doc "Finds the CLI's active grant. Never copy a host driver into a personal preference."
  @spec current(tools :: [Tool.t()]) :: map() | nil
  def current(tools) do
    case Tool.fetch(tools, "browser_open") do
      {:ok, %Actions{config: %{driver: nil} = config}} -> config
      _ -> nil
    end
  end

  @doc "Resolves startup switches and the actual catalog, without launching an engine."
  @spec read(control :: map(), session :: pid(), environment :: term()) ::
          {:ok, map()} | {:error, term()}
  def read(control, session, environment) do
    tools = Session.tools(session)

    with :ok <- editable(tools) do
      config = current(tools)
      choice = %{enabled: not is_nil(config), settings: control.active}
      status = Status.status(config || :disabled, %{environment: environment})
      {:ok, %{choice: choice, id: config && config.id, status: status}}
    end
  end

  defp editable(tools) do
    if Enum.any?(tools, fn tool ->
         Tool.name(tool) in Actions.names() and not match?(%Actions{config: %{driver: nil}}, tool)
       end),
       do: {:error, "Browser tools are managed by this host."},
       else: :ok
  end

  @doc "Applies the reviewed choice to an idle session. Persistence is an explicit second scope."
  @spec change(
          control :: map(),
          session :: pid(),
          original :: map(),
          choice :: choice(),
          save? :: boolean()
        ) ::
          {:ok, map()} | {:error, term()}
  def change(control, session, original, choice, save?) do
    previous = ToolSet.read(session)
    old = current(previous.tools)

    with :ok <- available(Session.info(session)),
         :ok <- editable(previous.tools),
         true <- (old && old.id) == original.id,
         true <- Settings.valid?(choice.settings),
         {options, spec} = control.configure.(choice),
         :ok <- validate_plan(options, choice),
         :ok <- preflight(control, choice, save?),
         {:ok, active} <- equip(session, previous, old, options, spec, choice != original.choice) do
      saved = persist(control, session, choice, save?)
      result(control, options, choice, session, active, saved)
    else
      false -> {:error, :stale_catalog}
      {:error, _} = error -> error
    end
  end

  defp available(%{status: :busy}), do: {:error, :busy}
  defp available(%{ready?: false}), do: {:error, "Wait for the tool catalog to finish loading."}
  defp available(_info), do: :ok

  defp validate_plan(options, %{enabled: true}),
    do: Settings.validate_check(options.config.settings)

  defp validate_plan(_options, _choice), do: :ok

  defp equip(_session, _previous, old, _options, _spec, false), do: {:ok, old}

  defp equip(session, previous, old, options, spec, true) do
    info = Session.info(session)
    {modules, specs} = extensions(options, spec, info.cwd)
    base = Harness.new(tools: strip(previous.tools), max_requests: previous.max_requests)

    with :ok <- compatible(previous.context, old),
         {:ok, harness} <- Harness.assemble(base, specs),
         change = replacement(previous, modules, harness),
         {:ok, _} <- ToolSet.commit(session, previous, change) do
      config = current(change.tools)
      if old && old != config, do: Owner.retire(info.supervisor, session, old)
      {:ok, config}
    end
  end

  # A browser check captures its launch options inside Verify's stop hook.
  # Rebuild that hook with the tools, or disabling the extension would leave
  # a second route to the old grant on the next edit.
  defp extensions(options, spec, cwd) do
    if match?(%{"browser" => _}, Config.get(options.config, "verify")) and
         "verify" not in Config.get(options.config, "disabled_extensions", []) and
         not is_nil(options.host.state_dir) do
      check = Recipe.verify(options, Recipe.checkpoints_dir(options), spec)
      verify = if check, do: [{Verify, Keyword.put(check, :cwd, cwd)}], else: []
      {[Browser, Verify], List.wrap(spec) ++ verify}
    else
      {[Browser], List.wrap(spec)}
    end
  end

  # A separately installed extension may own a narrower catalog or wrap
  # these tools. Do not reinsert something it deliberately removed.
  defp compatible(context, old) do
    applied = get_in(context, ["extensions", "applied"]) || []
    loaded = get_in(context, ["extensions", "loaded"]) || []
    names = Enum.map(loaded, & &1["module"])

    if (is_nil(old) and Enum.any?(applied, &(&1["module"] == inspect(Browser)))) or
         Enum.any?(applied, &(&1["module"] in names and "tools" in &1["changes"])) do
      {:error, "This session uses a custom tool catalog."}
    else
      :ok
    end
  end

  defp replacement(previous, modules, harness) do
    context = previous.context
    extensions = Map.get(context, "extensions", %{})
    names = Enum.map(modules, &inspect/1)
    others = Enum.reject(Map.get(extensions, "applied", []), &(&1["module"] in names))
    updated = Map.put(extensions, "applied", others ++ harness.applied)
    assembly = assembly(previous, harness)

    status =
      List.first(harness.contributions || []) || Contribution.new!("browser", Status, :disabled)

    %{
      modules: modules,
      tools: harness.tools,
      hooks: harness.hooks || [],
      status: status,
      max_requests: harness.max_requests,
      context: context |> Map.put("extensions", updated) |> Map.put("assembly", assembly)
    }
  end

  defp assembly(previous, harness) do
    recipe =
      previous.context["assembly"] ||
        %{
          "version" => 1,
          "tools" => for(tool <- previous.tools, is_atom(tool), do: to_string(tool)),
          "system" => previous.system,
          "extensions" => [],
          "required" => []
        }

    limits = Map.put(recipe["limits"] || %{}, "max_requests", harness.max_requests)

    recipe
    |> Map.put("limits", limits)
    |> Map.put("public_browser", Settings.public_catalog?(harness.tools))
  end

  @doc "Keeps the standard tool mode in sync without replacing unrelated tools."
  @spec standard(tools :: [Tool.t()], config :: map() | nil) :: [Tool.t()]
  def standard(tools, nil), do: strip(tools)

  def standard(tools, config) do
    Enum.map(strip(tools), &Fetch.wrap(&1, config)) ++ Actions.tools(config)
  end

  defp strip(tools) do
    tools
    |> Enum.reject(&match?(%Actions{}, &1))
    |> Enum.map(fn
      %Fetch{http: http} -> http
      other -> other
    end)
  end

  defp stored(settings) do
    %{
      enabled: "browser" not in Map.get(settings, "disabled_extensions", []),
      settings: Map.get(settings, "browser", %{})
    }
  end

  defp preflight(_control, _choice, false), do: :ok

  defp preflight(%{path: nil}, _choice, true),
    do: {:error, "No personal config file is available."}

  defp preflight(control, choice, true) do
    with {:ok, config} <- Config.load(control.path),
         %{} = updated <- write_choice(config.settings, control, choice),
         do: Validation.validate(updated)
  end

  defp unchanged(control, settings) do
    if stored(settings) == control.baseline,
      do: :ok,
      else: {:error, "Browser settings changed on disk. Reopen lmx before saving."}
  end

  defp persist(_control, _session, _choice, false), do: :session

  defp persist(control, session, choice, true) do
    with :ok <- Config.update(control.path, &write_choice(&1, control, choice)) do
      ConfigReload.browser_saved(session, choice)
      :saved
    end
  end

  defp write_choice(settings, control, choice) do
    with :ok <- unchanged(control, settings),
         do: Settings.put_preferences(settings, choice.enabled, choice.settings)
  end

  defp result(control, options, choice, session, active, saved) do
    control = %{control | active: choice.settings}

    control =
      if saved == :saved,
        do: %{control | baseline: choice, defaults: %{settings: choice.settings, config: active}},
        else: control

    {:ok,
     %{
       saved: saved,
       control: control,
       config: active,
       statuses: Session.tool_status(session),
       cap: Session.info(session).max_requests,
       callbacks: if(saved == :saved, do: control.callbacks.(options))
     }}
  end
end
