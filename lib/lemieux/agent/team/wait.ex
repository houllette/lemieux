defmodule Lemieux.Agent.Team.Wait do
  @moduledoc false

  alias Lemieux.Agent.Team.{Board, Journal, Scheduler}
  alias Lemieux.Clock

  @doc "Keep model-directed waits shorter than the surrounding tool deadline."
  @spec max_timeout() :: pos_integer()
  def max_timeout, do: 90_000

  @doc "Waiters are monitored, so cancelling a tool or hook withdraws its pending reply."
  @spec start(state :: map(), from :: GenServer.from(), attrs :: map()) :: tuple()
  def start(state, from, attrs) do
    timeout = Map.get(attrs, "timeout_ms", 25_000)
    until = Map.get(attrs, "until", "idle")
    revision = Map.get(attrs, "after", state.revision)

    if timeout in 0..max_timeout() and until in ~w(change idle) and is_integer(revision) and
         revision >= 0 do
      wait(state, from, {until, revision}, timeout)
    else
      {:reply, {:error, :invalid_wait}, state}
    end
  end

  @doc "Hold the lead's ordinary stop hook until its active work produces a report."
  @spec boundary(state :: map(), from :: GenServer.from(), name :: String.t() | nil) :: tuple()
  def boundary(state, from, "lead"), do: wait(state, from, :boundary, nil)
  def boundary(state, _from, nil), do: {:reply, :allow, state}

  def boundary(state, _from, name) do
    if Board.directed?(state.board, name) and state.status == "running" do
      {:reply, {:deny, "Read the outstanding directed question or handoff before finishing."},
       state}
    else
      {:reply, :allow, state}
    end
  end

  defp wait(state, {caller, _} = from, kind, timeout) do
    ref = Process.monitor(caller)
    timer = if timeout, do: Clock.send_after(state.policy.clock, self(), {:timeout, ref}, timeout)
    next = put_in(state, [:waiters, ref], %{from: from, timer: timer, kind: kind})
    {:noreply, notify(next)}
  end

  @doc "Unblocks waiting callers after all transitions for an event have settled."
  @spec notify(state :: map()) :: map()
  def notify(state) do
    Enum.reduce(state.waiters, state, fn {ref, waiter}, state ->
      if ready?(state, waiter.kind), do: reply(state, ref, false), else: state
    end)
  end

  defp ready?(state, {"change", revision}),
    do: state.revision > revision or not Scheduler.active?(state)

  defp ready?(state, _), do: not Scheduler.active?(state)

  @doc "A timeout returns current progress. Late timer messages are harmless."
  @spec reply(state :: map(), ref :: reference(), timeout? :: boolean()) :: map()
  def reply(state, ref, timeout?) do
    case state.waiters[ref] do
      nil ->
        state

      waiter ->
        {response, state} = response(state, waiter.kind, timeout?)
        GenServer.reply(waiter.from, response)
        remove(state, ref)
    end
  end

  defp response(%{status: "expired"} = state, :boundary, _) do
    {Journal.interruption(state.parent, state.lead_id), state}
  end

  defp response(state, :boundary, _) do
    through = List.last(Board.pending(state.board, "lead"))

    unfinished =
      for t <- state.tasks, t["status"] in ~w(pending queued blocked failed), do: t["id"]

    writers = unreviewed(state.members)
    marker = {through["id"] || elem(state.reminded, 0), unfinished, writers}

    changed? = marker != state.reminded and (through != nil or unfinished != [] or writers != [])

    if (changed? or state.operator_stops != []) and state.status in ~w(running paused) do
      text = feedback(unfinished, writers, state.operator_stops)
      {{:deny, text}, %{state | reminded: marker, operator_stops: []}}
    else
      {:allow, state}
    end
  end

  defp response(state, _kind, timeout?) do
    status = Journal.status(state, "lead") |> Map.put("timed_out", timeout?)
    {{:ok, status}, state}
  end

  defp unreviewed(members) do
    for {name, %{"paths" => [_ | _], "status" => "idle"} = member} <- members,
        member["reviewed"] != true,
        do: {name, member["task_id"]}
  end

  defp feedback([], [], []),
    do: "Team reports arrived. Check the new evidence, then synthesize your answer."

  defp feedback(ids, writers, stopped) do
    cancellation =
      if stopped != [] do
        "The operator stopped #{Enum.join(stopped, ", ")} before completion. Do not restart cancelled work. Explain any gaps."
      end

    tasks =
      if ids != [] do
        "Unfinished team tasks include #{Enum.join(ids, ", ")}. Check team status, assign open work or explain remaining blockers before concluding."
      end

    review =
      if writers != [] do
        names = Enum.map_join(writers, ", ", &elem(&1, 0))

        "Changes from #{names} are isolated. Read each team review through its final page. Integrate only accepted work within the user's request or report what remains unapplied."
      end

    [cancellation, tasks, review] |> Enum.reject(&is_nil/1) |> Enum.join("\n")
  end

  @doc "Releases both monitor and timer."
  @spec remove(state :: map(), ref :: reference()) :: map()
  def remove(state, ref) do
    Process.demonitor(ref, [:flush])
    if timer = state.waiters[ref].timer, do: Clock.cancel(state.policy.clock, timer)
    update_in(state.waiters, &Map.delete(&1, ref))
  end
end
