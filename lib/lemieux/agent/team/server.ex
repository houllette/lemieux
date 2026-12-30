defmodule Lemieux.Agent.Team.Server do
  @moduledoc false
  use GenServer, restart: :temporary

  alias Lemieux.Agent.Team.{Actions, Delivery, Integration, Journal, Members, Scheduler, Wait}
  alias Lemieux.Clock
  alias Lemieux.Session
  alias Lemieux.Supervisor, as: Sup

  @doc false
  @spec start_link(opts :: {pid(), map(), map(), map()}) :: GenServer.on_start()
  def start_link({_parent, ctx, _policy, _source} = opts) do
    name = {:via, Registry, {Sup.background_registry(ctx.supervisor), {:team, ctx.id}}}
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init({parent, ctx, policy, source}) do
    ref = Process.monitor(parent)
    :ok = Session.subscribe(parent, self())
    id = source.id
    deadline = Session.budget(parent).time_left_ms
    timeout = min(policy.settings["timeout_ms"], deadline || policy.settings["timeout_ms"])
    policy = Map.put(policy, :deadline_at, Clock.now_ms(policy.clock) + timeout)
    timer = Clock.send_after(policy.clock, self(), :expired, timeout)

    state = %{
      id: id,
      lead_id: ctx.id,
      parent: parent,
      parent_ref: ref,
      runtime: ctx.supervisor,
      store: ctx.store,
      job_budget: ctx.job_budget,
      observed: %{},
      unmetered: %{},
      policy: policy,
      timer: timer,
      status: "running",
      mode: policy.settings["mode"],
      sessions: %{},
      grants: %{},
      monitors: %{},
      members: source.members,
      tasks: source.tasks,
      answers: %{},
      deliveries: %{},
      wakes: %{},
      waiters: %{},
      transaction: nil,
      workspace: nil,
      reminded: {nil, [], []},
      operator_stops: [],
      registered?: false
    }

    journal = Journal.open(parent, ctx.id, id)
    {:ok, state |> Map.merge(journal) |> Map.put(:initial_revision, journal.revision)}
  end

  @impl true
  def handle_call({:prepare, session}, _from, state) do
    case Members.identity(state, session) do
      nil ->
        {:reply, :none, state}

      name ->
        {response, state} = Delivery.prepare(state, name)
        {:reply, response, state}
    end
  end

  def handle_call({:boundary, session}, from, state),
    do: Wait.boundary(state, from, Members.identity(state, session))

  def handle_call({:host, parent, operation}, _from, %{parent: parent} = state),
    do: host(state, operation)

  def handle_call({:host, _, _}, _from, state), do: {:reply, {:error, :stale_team}, state}

  def handle_call({:command, session, attrs, writer?}, from, state) do
    case Members.identity(state, session) do
      nil -> {:reply, {:error, :unknown_member}, state}
      "lead" -> lead(state, from, attrs, writer?)
      name -> command(state, name, attrs, false)
    end
  end

  defp lead(state, from, %{"action" => "wait"} = attrs, false), do: Wait.start(state, from, attrs)

  defp lead(state, _from, %{"action" => "stop"}, false),
    do: {:stop, :normal, {:ok, %{"status" => "stopped"}}, shutdown(state, "stopped")}

  defp lead(state, from, %{"action" => "integrate"} = attrs, true),
    do: Integration.start(state, from, attrs)

  defp lead(state, _from, attrs, writer?), do: command(state, "lead", attrs, writer?)

  defp command(state, sender, attrs, writer?) do
    case Actions.execute(state, sender, attrs, writer?) do
      {:ok, next, result} ->
        {:reply, {:ok, result}, Wait.notify(next)}

      error when state.revision == state.initial_revision ->
        # No grant has been used. A rejected first action must neither hide
        # an archived team nor pin the wrong policy for the next attempt.
        Clock.cancel(state.policy.clock, state.timer)
        Registry.unregister(Sup.background_registry(state.runtime), {:team, state.lead_id})
        {:stop, :normal, error, state}

      error ->
        {:reply, error, state}
    end
  end

  defp host(state, :roster), do: {:reply, {:ok, Journal.status(state, "lead")}, state}
  defp host(state, {:snapshot, opts}), do: {:reply, {:ok, Journal.snapshot(state, opts)}, state}

  defp host(state, {:inspect, name, expected}) do
    reply =
      with {:ok, pid} <- Members.identify(state, name, expected) do
        {:ok, %{session: Session.snapshot(pid), member: Members.detail(state, name)}}
      end

    {:reply, reply, state}
  catch
    :exit, _ -> {:reply, {:error, :member_unavailable}, state}
  end

  defp host(state, {:message, name, text, expected}) do
    case Members.identify(state, name, expected) do
      {:ok, _} ->
        attrs = %{"action" => "message", "to" => name, "text" => text, "kind" => "handoff"}
        control(state, attrs)

      error ->
        {:reply, error, state}
    end
  end

  defp host(state, {:cancel, name, expected}) do
    case Members.identify(state, name, expected) do
      {:ok, _} -> control(state, %{"action" => "cancel", "name" => name}, :operator)
      error -> {:reply, error, state}
    end
  end

  defp host(state, :pause), do: {:reply, :ok, transition(%{state | status: "paused"})}

  defp host(state, :resume) do
    case Scheduler.authorize_resume(state) do
      :ok -> {:reply, :ok, transition(%{state | status: "running"})}
      error -> {:reply, error, state}
    end
  end

  defp host(state, {:mode, mode}), do: control(state, %{"action" => "mode", "mode" => mode})
  defp host(state, :stop), do: {:stop, :normal, :ok, shutdown(state, "stopped")}
  defp host(state, :detach), do: {:stop, :normal, :ok, shutdown(state, "interrupted")}

  defp control(state, attrs, sender \\ "lead") do
    case command(state, sender, attrs, false) do
      {:reply, {:ok, _}, next} -> {:reply, :ok, next}
      other -> other
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{parent_ref: ref} = state) do
    # The lead has already vanished. Its last committed checkpoint will be
    # projected as interrupted. Do not append to an absent or reopened writer.
    state = state |> Integration.cancel() |> Members.close_all()
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{transaction: %{caller: ref}} = state),
    do: {:noreply, state |> Integration.cancel() |> transition()}

  def handle_info(
        {:DOWN, _, :process, pid, _} = message,
        %{workspace: pid, transaction: tx} = state
      )
      when not is_nil(tx),
      do: Integration.response(state, message)

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.waiters, ref),
      do: {:noreply, Wait.remove(state, ref)}

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    {name, monitors} = Map.pop(state.monitors, ref)
    state = %{state | monitors: monitors}

    if state.sessions[name] == pid,
      do: {:noreply, state |> Scheduler.lost(name) |> transition()},
      else: {:noreply, state}
  end

  def handle_info({:timeout, ref}, state), do: {:noreply, Wait.reply(state, ref, true)}
  def handle_info(:expired, state), do: {:stop, :normal, shutdown(state, "expired")}

  def handle_info({:parent_cancel, _reason}, state),
    do: {:stop, :normal, shutdown(state, "stopped")}

  def handle_info({:lemieux, id, {:finished, reason}}, %{lead_id: id} = state)
      when reason != :stop, do: {:stop, :normal, shutdown(state, "stopped")}

  def handle_info({:lemieux, id, {:entry, entry}}, %{lead_id: id} = state),
    do: {:noreply, Delivery.record(state, "lead", entry)}

  def handle_info({:lemieux, id, _event}, %{lead_id: id} = state), do: {:noreply, state}

  def handle_info({:lemieux, id, event}, state) do
    name =
      Enum.find_value(state.members, fn {key, member} -> member["session_id"] == id && key end)

    if state.sessions[name],
      do: {:noreply, member_event(state, name, event)},
      else: {:noreply, state}
  end

  def handle_info(message, %{transaction: tx} = state) when not is_nil(tx),
    do: Integration.response(state, message)

  def handle_info(_late, state), do: {:noreply, state}

  defp member_event(
         state,
         name,
         {:entry,
          %{type: :error, payload: %{"source" => "notification", "notification_id" => id}}}
       ) do
    member = state.members[name]

    if member["status"] == "running" and
         id == Scheduler.notification_id(state.id, member["task_id"]),
       do: state |> Scheduler.finish(name, :dispatch_failed) |> transition(),
       else: state
  end

  defp member_event(state, name, {:entry, entry}) do
    state
    |> put_in([:observed, name], entry.seq)
    |> Delivery.record(name, entry)
    |> Journal.usage(name, entry)
    |> Scheduler.answer(name, entry)
  end

  defp member_event(state, name, {:finished, reason}) do
    if state.members[name]["status"] == "running",
      do: state |> Scheduler.finish(name, reason) |> transition(),
      else: state
  end

  defp member_event(state, name, {:tool_approval, %{id: id}}) do
    pid = state.sessions[name]

    case Session.resolve_tool(
           pid,
           id,
           {:deny, "No unattended approval. Report this blocker to lead."}
         ) do
      {:error, :unscoped_resolution} -> Session.cancel(pid)
      _ -> :ok
    end

    state
  catch
    :exit, _ -> state
  end

  defp member_event(state, _name, _other), do: state

  defp transition(state), do: state |> Scheduler.commit() |> Wait.notify()

  @impl true
  def format_status(%{state: state} = status) do
    # Never copy connections, credentials or private messages into crash logs.
    %{status | state: Map.take(state, [:id, :lead_id, :status, :revision])}
  end

  defp shutdown(state, status) do
    Clock.cancel(state.policy.clock, state.timer)

    state =
      %{state | status: status} |> Integration.cancel() |> Members.close_all() |> transition()

    # A caller can inspect history or start a fresh run as soon as stop
    # returns. Registry ordinarily drops the pid only after that reply.
    Registry.unregister(Sup.background_registry(state.runtime), {:team, state.lead_id})
    state
  end
end
