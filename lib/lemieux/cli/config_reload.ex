defmodule Lemieux.CLI.ConfigReload do
  @moduledoc """
  Polls the active config path for an interactive session. Reading the path
  afresh also detects editors' atomic rename saves, without a filesystem
  watcher dependency. A single one-second poll coalesces saves. The process
  lives only as long as both the screen and session.

  Compaction settings and provider definitions reload together only if the
  shared name is unchanged and inference stays local or off. A change to
  the shared selection requires a restart so that the two features cannot
  pick up different halves of the same save. The full file
  is validated first. Live fields are resolved together against the original
  startup settings, so a pending routing or credential change cannot leak
  into an active provider.
  Hook replacement is an atomic idle-only session call. Failed reads and
  failed provider resolution retain the previous working hooks. Existing
  extension documents keep all compaction and budget history.
  """
  use GenServer
  alias Lemieux.CLI.Browser.Settings, as: BrowserSettings
  alias Lemieux.CLI.{Config, SystemOneCompaction, SystemOneInference}
  alias Lemieux.CLI.Tasks.Agents
  alias Lemieux.{Harness, Session}
  @live ~w(systemone_compaction systemone_providers)

  @doc "Starts polling a configured interactive session; hermetic sessions do nothing."
  @spec start(
          session :: pid(),
          app :: pid(),
          options :: Lemieux.CLI.Options.t(),
          opts :: keyword()
        ) :: GenServer.on_start() | :ignore
  def start(session, app, options, opts \\ []) do
    if is_binary(Config.path(options.config)) and is_pid(app) do
      runtime = Session.info(session).supervisor

      child = {__MODULE__, {session, app, options, opts}}
      spec = Supervisor.child_spec(child, restart: :temporary)

      DynamicSupervisor.start_child(Lemieux.Supervisor.background_supervisor(runtime), spec)
    else
      :ignore
    end
  end

  @doc false
  @spec start_link(args :: tuple()) :: GenServer.on_start()
  def start_link({session, _app, _options, _opts} = args) do
    info = Session.info(session)

    name =
      {:via, Registry,
       {Lemieux.Supervisor.background_registry(info.supervisor), {:config_reload, info.id}}}

    GenServer.start_link(__MODULE__, args, name: name)
  end

  @doc "Rechecks a save immediately before a new prompt is dispatched."
  @spec before_prompt(session :: pid()) :: :ok
  def before_prompt(session), do: notify(session, :poll)

  @doc """
  Checks the current file for an explicit restart. The last notice may have
  expired or been dismissed, or a save may have landed between polls.
  """
  @spec restart_status(session :: pid()) :: :current | :pending | {:error, atom()}
  def restart_status(session) do
    info = Session.info(session)

    if info.status == :idle and info.queued_steers == [] and info.queued_follow_ups == [] and
         Agents.team_settled?(session, info) and
         not Enum.any?(
           Lemieux.Background.list_tree(info.supervisor, info.id),
           &(&1.status == :running)
         ) do
      notify_info(info, :restart_status, :current)
    else
      {:error, :busy}
    end
  catch
    :exit, _disconnected -> {:error, :unavailable}
  end

  @doc "Acknowledges just the browser fields saved and applied by this screen."
  @spec browser_saved(session :: pid(), choice :: map()) :: :ok
  def browser_saved(session, choice), do: notify(session, {:browser_saved, choice})

  defp notify(session, message), do: notify_info(Session.info(session), message, :ok)

  defp notify_info(info, message, default) do
    case Registry.lookup(
           Lemieux.Supervisor.background_registry(info.supervisor),
           {:config_reload, info.id}
         ) do
      [{watcher, _}] -> GenServer.call(watcher, message)
      [] -> default
    end
  end

  @doc false
  @spec poll(watcher :: pid()) :: :ok
  def poll(watcher), do: GenServer.call(watcher, :poll)

  @impl true
  def init({session, app, options, opts}) do
    Process.monitor(session)
    Process.monitor(app)

    live? =
      not Keyword.has_key?(opts, :profile) and options.extension_profile == nil and
        not options.build_ext and
        "systemone_compaction" not in Config.get(options.config, "disabled_extensions", []) and
        (SystemOneInference.mode(options.config) in ["off", "deterministic"] or
           is_nil(SystemOneInference.settings(options.config)["provider"]))

    state = %{
      session: session,
      app: app,
      options: options,
      startup: options.config,
      active: options.config,
      live: if(live?, do: @live, else: []),
      restart?: match?(%{restart: fun} when is_function(fun, 1), opts[:updates]),
      status: :current,
      notice: nil
    }

    Process.send_after(self(), :poll, 1_000)
    {:ok, state}
  end

  @impl true
  def handle_info(:poll, state) do
    Process.send_after(self(), :poll, 1_000)
    {:noreply, refresh(state)}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:stop, :normal, state}

  @impl true
  def handle_call(:poll, _from, state), do: {:reply, :ok, refresh(state)}

  def handle_call(:restart_status, _from, state) do
    state = refresh(state)
    {:reply, state.status, state}
  end

  def handle_call({:browser_saved, choice}, _from, state) do
    startup = state.startup

    settings =
      BrowserSettings.put_preferences(
        startup.settings,
        choice.enabled,
        choice.settings
      )

    {:reply, :ok, refresh(%{state | startup: %{startup | settings: settings}})}
  end

  defp refresh(state) do
    case Config.load(Config.path(state.startup)) do
      {:ok, config} ->
        update(state, config)

      {:error, _reason} ->
        notice(%{state | status: {:error, :invalid_config}}, :warning, [
          "Config could not be reloaded. Fix the file or schema version; the last working settings remain active."
        ])
    end
  end

  defp update(state, config) do
    # A save can change the shared name, definitions and compaction mode
    # together. Applying only the latter two could use the old destination.
    live =
      if config.settings["systemone_provider"] == state.startup.settings["systemone_provider"],
        do: state.live,
        else: []

    changed = Enum.filter(changed(state.active.settings, config.settings), &(&1 in live))
    pending = changed(state.startup.settings, config.settings) -- live

    effective = %{
      state.startup
      | settings:
          Map.merge(Map.drop(state.startup.settings, live), Map.take(config.settings, live))
    }

    case apply_live(state, effective, changed) do
      {:ok, state} ->
        applied =
          if changed == [], do: [], else: ["Config reloaded: #{Enum.join(changed, ", ")}."]

        status = if pending == [], do: :current, else: :pending
        kind = if pending == [], do: :info, else: :warning
        notice(%{state | status: status}, kind, applied ++ restart_notice(state, pending))

      {:error, :busy} ->
        notice(%{state | status: {:error, :busy}}, :info, [
          "Config changed. Supported changes will apply after the active turn finishes."
        ])

      {:error, _reason} ->
        notice(%{state | status: {:error, :invalid_config}}, :warning, [
          "Config could not be applied. Check the System One provider settings; the last working settings remain active."
        ])
    end
  end

  defp restart_notice(_state, []), do: []

  defp restart_notice(%{restart?: true}, fields),
    do: [
      "Config changed (#{Enum.join(fields, ", ")}) · /update to restart and resume this session."
    ]

  defp restart_notice(_state, fields),
    do: ["Config changed. Restart lmx to apply: #{Enum.join(fields, ", ")}."]

  defp apply_live(state, _config, []), do: {:ok, state}

  defp apply_live(state, config, _changed) do
    with {:ok, spec} <- SystemOneCompaction.spec(config, state.options.ixway),
         {:ok, hooks} <- hooks(spec),
         :ok <- Session.replace_request_hooks(state.session, LemieuxSystemOneCompaction, hooks) do
      {:ok, %{state | active: config}}
    end
  end

  defp hooks(nil), do: {:ok, []}

  defp hooks(spec) do
    case Harness.assemble(%Harness{}, [spec]) do
      {:ok, harness} -> {:ok, Keyword.get_values(harness.hooks || [], :prepare_next_turn)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp changed(previous, current),
    do:
      (Map.keys(previous) ++ Map.keys(current))
      |> Enum.uniq()
      |> Enum.filter(&(Map.get(previous, &1) != Map.get(current, &1)))
      |> Enum.sort()

  defp notice(state, kind, texts) do
    value = {kind, texts}

    if state.notice != value,
      do: send(state.app, {:config_reload_notice, state.session, kind, texts})

    %{state | notice: value}
  end
end
