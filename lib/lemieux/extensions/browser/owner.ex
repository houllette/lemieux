defmodule Lemieux.Extensions.Browser.Owner do
  @moduledoc false
  use GenServer, restart: :temporary

  alias Lemieux.Environment
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Browser.Evidence
  alias Lemieux.Extensions.Browser.Worker
  alias Lemieux.Session
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Tool

  # The coordinator never waits on browser I/O. It outlives browser_close to
  # enforce one step budget across opens. The linked worker owns every live
  # handle and dies on cancellation, timeout or loss of the session.
  @doc "Routes a browser operation to the session coordinator that owns its budget and worker."
  @spec call(config :: Browser.t(), op :: String.t(), args :: map(), context :: map()) ::
          Tool.run_return()
  def call(config, op, args, %{session: owner, supervisor: sup, environment: _} = context)
      when is_pid(owner) and is_atom(sup) do
    session = if config[:check], do: config.check.owner, else: owner

    with {:ok, pid} <- lookup(sup, session, config) do
      unless config[:check], do: watch_turn(pid, op, context)
      GenServer.call(pid, {op, args, context}, :infinity)
    end
  catch
    :exit, _ -> failed(op, "browser owner stopped")
  end

  def call(_config, _op, _args, _context), do: {:error, "a mounted browser session is required"}

  # When the user cancels during model inference or a parked approval
  # there is no in-flight driver call to monitor. Session subscriptions
  # are idempotent and drop when the owner dies. A standalone plan instead
  # monitors its short-lived caller.
  defp watch_turn(pid, "browser_open", %{
         session: session,
         tool_execution_ref: ref,
         tool_wave_id: _
       })
       when is_reference(ref),
       do: Session.subscribe(session, pid)

  defp watch_turn(_, _, _), do: :ok

  @doc "Releases a standalone plan's coordinator even if its close call was refused."
  @spec dispose(config :: Browser.t(), context :: map()) :: :ok
  def dispose(%{check: %{owner: owner}} = config, %{supervisor: sup}) do
    release(sup, owner, config.id)
  end

  @doc "Discards a retired grant, its live tab and the per-scope render coordinators."
  @spec retire(supervisor :: atom(), owner :: pid(), config :: Browser.t()) :: :ok
  def retire(sup, owner, config) do
    release(sup, owner, config.id)

    if config.render do
      scopes = if config.origins == :public, do: [:public], else: Enum.map(config.origins, &[&1])
      Enum.each(scopes, &release(sup, owner, {:render, config.id, &1}))
    end

    :ok
  end

  defp release(sup, owner, id) do
    registry = Sup.background_registry(sup)

    case Registry.lookup(registry, {__MODULE__, owner, id}) do
      [{pid, _}] -> GenServer.stop(pid)
      [] -> :ok
    end
  catch
    :exit, {:noproc, _} -> :ok
  end

  defp environment(%{driver: nil} = config, env) do
    if match?({:ok, _}, Environment.local_files(env)) and
         (config.local_process or is_nil(Sandbox.describe(env))),
       do: :ok,
       else: {:error, "sandboxed and remote environments require a host browser driver"}
  end

  defp environment(_config, _env), do: :ok

  defp lookup(sup, owner, config) do
    registry = Sup.background_registry(sup)
    key = {__MODULE__, owner, config.id}

    case Registry.lookup(registry, key) do
      [{pid, _}] -> {:ok, pid}
      [] -> start(sup, {registry, key}, owner, config)
    end
  end

  defp start(sup, name, owner, config) do
    case DynamicSupervisor.start_child(
           Sup.background_supervisor(sup),
           {__MODULE__, {name, owner, config}}
         ) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      _ -> {:error, "could not start browser owner"}
    end
  end

  @doc "Starts the coordinator registered for this session and browser configuration."
  @spec start_link(init :: tuple()) :: GenServer.on_start()
  def start_link({name, owner, config}),
    do: GenServer.start_link(__MODULE__, {owner, config}, name: {:via, Registry, name})

  @impl true
  def init({owner, config}) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       session: Process.monitor(owner),
       config: config,
       steps: config.max_steps,
       scope: nil,
       task: nil,
       pending: nil,
       profile: nil,
       timer: nil,
       port: nil,
       receiver: nil
     }}
  end

  # The coordinator must retain the live port until the OS process exits.
  # If a dying worker owns it, its exit closes the only handle we can
  # safely signal. Chromium then recreates its profile during shutdown.
  @impl true
  def handle_call({:launch, dir, opts}, {receiver, _}, %{profile: dir, port: nil} = state)
      when is_binary(dir) do
    port = Port.open({:spawn_executable, "/bin/sh"}, opts)
    {:reply, {:ok, port}, %{state | port: port, receiver: receiver}}
  rescue
    _error in [ErlangError, ArgumentError] -> {:reply, {:error, :launch_failed}, state}
  end

  def handle_call(_, _, %{pending: pending} = state) when not is_nil(pending),
    do: {:reply, {:error, "browser is busy"}, state}

  def handle_call({"browser_close", _, _}, _, %{task: nil} = state),
    do: {:reply, {:ok, "Browser already closed."}, state}

  def handle_call({op, _, _}, _, %{steps: 0} = state) when op != "browser_close",
    do: {:reply, {:error, "browser step budget exhausted"}, stop_worker(state)}

  def handle_call({op, _, _}, _, %{task: task, config: config} = state)
      when not is_nil(task) and
             (op == "web_fetch_render" or (op == "browser_open" and config.origins != :public)),
      do: {:reply, {:error, "close the existing browser before opening another"}, state}

  def handle_call({op, _, _}, _, %{task: nil} = state)
      when op not in ["browser_open", "web_fetch_render"],
      do: {:reply, {:error, "no live browser, use browser_open"}, state}

  def handle_call({op, args, context}, {pid, _} = from, state) do
    # Only a cold open can spend the startup allowance. Following a link in
    # an existing tab shares the same timeout as other page operations.
    limit = if state.task, do: state.config.timeout_ms, else: state.config.startup_timeout_ms

    case ensure_worker(state, context) do
      {:ok, state} ->
        ref = Process.monitor(pid)
        timeout = min(limit, context[:deadline_ms] || limit)
        timer = Process.send_after(self(), {:deadline, ref}, timeout)
        send(state.task.pid, {:command, ref, op, args, timeout})
        pending = %{caller: ref, timer: timer, from: from, op: op}
        {:noreply, %{state | pending: pending, steps: max(state.steps - 1, 0)}}

      {:error, _} = error ->
        {:reply, error, stop_worker(state)}
    end
  end

  defp ensure_worker(%{task: nil, config: config} = state, context) do
    # Chromium creates Unix sockets under TMPDIR. The ordinary macOS
    # per-user temporary path plus profile and socket names exceeds sun_path.
    root = if :os.type() == {:unix, :darwin}, do: "/tmp", else: System.tmp_dir!()

    with :ok <- environment(config, context.environment),
         {:ok, dir} <- Evidence.directory(root, "lmx-browser") do
      owner = self()

      private = Map.take(context, [:supervisor, :session, :session_id, :environment, :cwd])

      task =
        Task.Supervisor.async(Sup.task_supervisor(context.supervisor), fn ->
          Worker.run(owner, config, Map.merge(private, %{profile_dir: dir, browser_owner: owner}))
        end)

      timer = Process.send_after(self(), {:expired, task.ref}, config.lifetime_ms)
      {:ok, %{state | task: task, profile: dir, timer: timer, scope: scope(context)}}
    end
  end

  # Keep the browser bound to the environment where it was opened. No
  # profile, tab or revision may cross a workspace or environment change.
  defp ensure_worker(state, context) do
    if scope(context) == state.scope,
      do: {:ok, state},
      else: {:error, "browser closed after an environment change, use browser_open"}
  end

  defp scope(context), do: Map.take(context, [:session, :environment, :cwd])

  @impl true
  def handle_info({port, _} = message, %{port: port} = state) when is_port(port) do
    send(state.receiver, message)
    {:noreply, state}
  end

  def handle_info({:EXIT, port, _reason} = message, %{port: port} = state) when is_port(port) do
    send(state.receiver, message)
    {:noreply, state}
  end

  def handle_info({:completed, ref, result, close?}, %{pending: %{caller: ref}} = state) do
    state = if close?, do: stop_worker(state), else: state
    {:noreply, reply(state, result)}
  end

  def handle_info({:lemieux, _, {:finished, reason}}, state) when reason != :stop,
    do: abort(state, "browser turn interrupted")

  def handle_info({:DOWN, ref, _, _, _}, %{session: ref} = state), do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, _, _, _}, %{pending: %{caller: ref}} = state),
    do: {:noreply, stop_worker(%{state | pending: nil})}

  def handle_info({:DOWN, ref, _, _, _}, %{task: %{ref: ref}} = state),
    do: abort(%{state | task: nil}, "browser worker stopped")

  def handle_info({:expired, ref}, %{task: %{ref: ref}} = state),
    do: abort(state, "browser lifetime expired")

  def handle_info({:deadline, ref}, %{pending: %{caller: ref}} = state),
    do: abort(state, "browser operation timed out")

  def handle_info(_late, state), do: {:noreply, state}

  defp abort(state, reason) do
    state = stop_worker(state)

    if state.pending,
      do: {:noreply, reply(state, failed(state.pending.op, reason))},
      else: {:noreply, state}
  end

  defp failed("browser_act", reason),
    do: Evidence.lost(reason)

  defp failed(_op, reason), do: {:error, reason}

  defp reply(%{pending: pending} = state, result) do
    Process.cancel_timer(pending.timer)
    Process.demonitor(pending.caller, [:flush])
    GenServer.reply(pending.from, result)
    %{state | pending: nil}
  end

  @impl true
  def terminate(_reason, state) do
    stop_worker(state)
    :ok
  end

  defp stop_worker(state) do
    if state.port, do: stop_port(state.port)
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    if state.timer, do: Process.cancel_timer(state.timer)
    if state.profile, do: File.rm_rf(state.profile)
    %{state | task: nil, timer: nil, profile: nil, port: nil, receiver: nil, scope: nil}
  end

  # Closing the CDP pipe alone can leave Chromium doing a delayed shutdown
  # and recreating a deleted profile. Only target the live port we launched,
  # before cancelling its owner. No PID or process group comes from page data.
  defp stop_child(port, pid, target) do
    if Port.info(port, :os_pid) == {:os_pid, pid},
      do: System.cmd("/bin/kill", ["-KILL", target], stderr_to_stdout: true)
  end

  defp stop_port(port) do
    with {:os_pid, pid} when pid > 1 <- Port.info(port, :os_pid) do
      monitor = :erlang.monitor(:port, port)
      target = Integer.to_string(pid)

      case System.cmd("/bin/kill", ["-KILL", "--", "-" <> target], stderr_to_stdout: true) do
        {_, 0} ->
          :ok

        _ ->
          stop_child(port, pid, target)
      end

      receive do
        {:DOWN, ^monitor, :port, ^port, _} -> :ok
      after
        500 -> Process.demonitor(monitor, [:flush])
      end
    end
  end
end
