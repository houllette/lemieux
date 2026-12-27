defmodule Lemieux.Subagent.Group.Cancellation do
  @moduledoc false

  alias Lemieux.Background.Completion
  alias Lemieux.Clock
  alias Lemieux.Entry
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Subagent.Group.Result, as: GroupResult
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Telemetry
  alias Lemieux.Transcript

  @terminal [:ok, :failed, :timeout, :cancelled, :budget_exhausted]
  # A child whose session replied to `cancel/2` has checkpointed its work, so its
  # snapshot is worth reading now rather than at the grace deadline. Bounded,
  # because this also runs for a child that missed its grace and may never answer
  # again — an unbounded read there turns one wedged child into a wedged fan-out.
  # What is lost is the in-memory usage, and a reservation charged in full is the
  # right answer for a child nobody could measure.
  @force_snapshot_ms 250

  @type callbacks :: %{
          required(:complete_child) => (map(), map(), atom(), [Entry.t()] -> map()),
          required(:maybe_finish) => (map() -> map()),
          required(:publish) => (map(), atom(), map() -> map())
        }

  @doc "Cancels every non-terminal child in the group."
  @spec cancel_all(
          state :: map(),
          status :: atom(),
          reason :: term(),
          from :: GenServer.from() | nil,
          callbacks :: callbacks()
        ) :: map()
  def cancel_all(%{result: %GroupResult{}} = state, _status, _reason, from, _callbacks) do
    if from, do: GenServer.reply(from, :ok)
    state
  end

  def cancel_all(state, status, reason, from, callbacks) do
    running =
      state.order |> Enum.map(&state.children[&1]) |> Enum.reject(&(&1.status in @terminal))

    begin(%{state | status: :cancelling}, running, status, reason, from, callbacks)
  end

  # Every child is asked to stop at once, and the group keeps running so their
  # answers can arrive. Cancelling serially meant a hung child delayed every
  # sibling behind it and then the caller; here each child gets its own grace
  # deadline and callers wait only for the children they targeted.
  @doc "Starts cancellation for `children`, preserving prior reasons and per-child deadlines."
  @spec begin(
          state :: map(),
          children :: [map()],
          status :: atom(),
          reason :: term(),
          from :: GenServer.from() | nil,
          callbacks :: callbacks()
        ) :: map()
  def begin(state, [], _status, _reason, from, _callbacks) do
    if from, do: GenServer.reply(from, :ok)
    state
  end

  def begin(state, children, status, reason, from, callbacks) do
    fresh =
      Enum.filter(children, fn child ->
        current = state.children[child.id]
        current.status not in @terminal and is_nil(current.cancel_status)
      end)

    state =
      if fresh != [] do
        Telemetry.event([:subagent, :cancel, :start], %{children: length(fresh)}, %{
          group_id: state.id,
          root_session_id: state.root_id,
          stop_reason: status
        })

        %{state | cancel_started_at: state.cancel_started_at || System.monotonic_time()}
      else
        state
      end

    # Cancel running children before queued ones so `cancel_deadlines` is
    # populated before any queued child settles synchronously mid-batch.
    {queued, active} = Enum.split_with(children, &(state.children[&1.id].status == :queued))

    state =
      Enum.reduce(active ++ queued, state, fn child, acc ->
        cancel_one(acc, acc.children[child.id], status, reason, callbacks)
      end)

    targets =
      children
      |> Enum.map(& &1.id)
      |> Enum.reject(&(state.children[&1].status in @terminal))
      |> MapSet.new()

    state = state |> add_waiter(from, targets) |> settle()

    # A queued child never started, so it is already terminal and there is
    # nothing left to wait for.
    callbacks.maybe_finish.(state)
  end

  # The grace interval for one or more children is over. Only children whose
  # own deadline has elapsed are terminated; later cancellations keep their
  # remaining grace period.
  @doc "Force-terminates only children whose cancellation grace deadline has elapsed."
  @spec handle_grace(
          state :: map(),
          token :: reference() | :earliest,
          callbacks :: callbacks()
        ) :: map()
  def handle_grace(%{cancel_deadlines: deadlines} = state, _token, _callbacks)
      when map_size(deadlines) == 0,
      do: state

  def handle_grace(state, token, callbacks) when is_reference(token) do
    if token == state.cancel_timer_token do
      expire_deadlines(state, Clock.now_ms(state.clock), callbacks)
    else
      state
    end
  end

  def handle_grace(state, :earliest, callbacks) do
    earliest = state.cancel_deadlines |> Map.values() |> Enum.min()
    cutoff = max(Clock.now_ms(state.clock), earliest)
    expire_deadlines(state, cutoff, callbacks)
  end

  @doc "Completes a cancelled child using a bounded snapshot of its session entries."
  @spec force_complete(state :: map(), child :: map(), callbacks :: callbacks()) :: map()
  def force_complete(state, child, callbacks) do
    callbacks.complete_child.(
      state,
      child,
      child.cancel_status || :cancelled,
      entries(state, child)
    )
  end

  @doc "Updates cancellation tracking when `child_id` reaches a terminal status."
  @spec on_child_terminal(state :: map(), child_id :: String.t()) :: map()
  def on_child_terminal(state, child_id) do
    if Map.has_key?(state.cancel_deadlines, child_id) do
      %{state | cancel_deadlines: Map.delete(state.cancel_deadlines, child_id)}
      |> settle()
    else
      reply_satisfied_waiters(state)
    end
  end

  # A cancellation is over as soon as every child it touched is terminal,
  # whether they stopped themselves or the grace deadline stopped them. The
  # caller is answered then rather than at the end of the grace interval,
  # so `cancel/3` costs the grace only when a child actually hangs.
  @doc "Replies to any newly satisfied cancellation waiters and keeps the grace timer current."
  @spec settle(state :: map()) :: map()
  def settle(state) do
    state = reply_satisfied_waiters(state)

    if map_size(state.cancel_deadlines) == 0 do
      finish_cancel(state)
    else
      reschedule_timer(state)
    end
  end

  @doc "Reads a bounded entry snapshot from a live child session or falls back to its store."
  @spec entries(state :: map(), child :: map()) :: [Entry.t()]
  def entries(state, %{session: session} = child) when is_pid(session) do
    stop_check(child)
    GenServer.call(session, {:assessment, :close}, @force_snapshot_ms)
    Session.snapshot(session, @force_snapshot_ms).entries
  catch
    :exit, _reason -> stored_entries(state, child.id)
  end

  def entries(_state, _child), do: []

  @doc "Reads and expands persisted transcript entries for `child_id`."
  @spec stored_entries(state :: map(), child_id :: String.t()) :: [Entry.t()]
  def stored_entries(state, child_id) do
    case Store.read(state.context.store, child_id) do
      {:ok, entries} -> Transcript.expand(entries)
      {:error, _reason} -> []
    end
  end

  @doc "Terminates an in-flight progress check process for `child`, if any."
  @spec stop_check(child :: map()) :: :ok | true
  def stop_check(%{check_pid: pid}) when is_pid(pid), do: Process.exit(pid, :kill)
  def stop_check(_child), do: :ok

  @doc "Terminates a child session under the group's session supervisor."
  @spec terminate_session(state :: map(), session :: pid()) :: :ok
  def terminate_session(state, session) do
    _ = DynamicSupervisor.terminate_child(Sup.session_supervisor(state.supervisor), session)
    :ok
  catch
    :exit, _reason -> :ok
  end

  @doc "Formats a cancellation reason for events and result uncertainties."
  @spec describe_reason(reason :: term()) :: String.t()
  def describe_reason(reason) when is_binary(reason), do: reason
  def describe_reason({:stalled, note}), do: "stalled: #{note}"
  def describe_reason(reason), do: inspect(reason)

  defp cancel_one(state, %{status: status}, _cancel_status, _reason, _callbacks)
       when status in @terminal,
       do: state

  # Already cancelling: preserve the original cancel status, reason, deadline,
  # and in-flight cancel task rather than overwriting them or spawning another.
  defp cancel_one(state, %{cancel_status: existing}, _status, _reason, _callbacks)
       when not is_nil(existing),
       do: state

  defp cancel_one(state, child, status, reason, callbacks) do
    state = remember_cancel(state, child, status, reason)
    ask_to_stop(state, state.children[child.id], status, reason, callbacks)
  end

  defp remember_cancel(state, child, status, reason) do
    stop_check(child)

    state
    |> put_in([:children, child.id, :cancel_reason], reason)
    |> put_in([:children, child.id, :cancel_status], status)
  end

  defp ask_to_stop(state, %{status: :queued} = child, status, _reason, callbacks) do
    callbacks.complete_child.(state, child, status, [])
  end

  defp ask_to_stop(state, %{session: session} = child, status, reason, callbacks)
       when is_pid(session) do
    deadline = Clock.now_ms(state.clock) + state.cancel_grace
    state = put_in(state.cancel_deadlines[child.id], deadline)

    state =
      callbacks.publish.(state, :child_cancelling, %{
        "child_id" => child.id,
        "status" => Atom.to_string(status),
        "reason" => describe_reason(reason)
      })

    group = self()

    Task.Supervisor.start_child(Sup.task_supervisor(state.supervisor), fn ->
      Completion.cancel(state.supervisor, child.id)
      # The child's own status is the cancellation reason the session records; the
      # caller's reason travels beside it in the envelope, because a session's stop
      # reasons are a closed vocabulary and a host's are not. A stall is the exception:
      # the child's transcript should say it stalled, not that it failed.
      safe_session_cancel(session, session_reason(status, reason))
      send(group, {:child_cancel_requested, child.id})
    end)

    state
  end

  defp ask_to_stop(state, child, status, _reason, callbacks),
    do: callbacks.complete_child.(state, child, status, [])

  defp safe_session_cancel(session, reason) do
    Session.cancel(session, reason)
  catch
    :exit, _reason -> :ok
  end

  defp expire_deadlines(state, cutoff, callbacks) do
    stragglers =
      state.cancel_deadlines
      |> Enum.filter(fn {_id, deadline} -> deadline <= cutoff end)
      |> Enum.map(fn {id, _deadline} -> state.children[id] end)
      |> Enum.reject(&(is_nil(&1) or &1.status in @terminal))

    state = %{
      state
      | cancel_timer_ref: nil,
        cancel_timer_at: nil,
        cancel_timer_token: nil,
        cancel_terminated: state.cancel_terminated + length(stragglers)
    }

    # Terminated first, then completed: a child that missed its grace may be wedged
    # in a way that makes every call into it block, including the snapshot and the
    # result append, so the coordinator stops talking to it before it needs anything
    # from it. Its transcript is durable, and the parent's copy is what replay reads.
    state =
      Enum.reduce(stragglers, state, fn child, acc ->
        current = acc.children[child.id]
        if current.session, do: terminate_session(acc, current.session)
        force_complete(acc, current, callbacks)
      end)

    settle(state)
  end

  defp add_waiter(state, nil, _targets), do: state

  defp add_waiter(state, from, targets) do
    if MapSet.size(targets) == 0 do
      GenServer.reply(from, :ok)
      state
    else
      %{state | cancel_waiters: [{from, targets} | state.cancel_waiters]}
    end
  end

  defp reply_satisfied_waiters(%{cancel_waiters: []} = state), do: state

  defp reply_satisfied_waiters(state) do
    {done, kept} =
      Enum.split_with(state.cancel_waiters, fn {_from, targets} ->
        Enum.all?(targets, &child_terminal?(state, &1))
      end)

    Enum.each(done, fn {from, _targets} -> GenServer.reply(from, :ok) end)
    %{state | cancel_waiters: kept}
  end

  defp child_terminal?(state, child_id) do
    case state.children[child_id] do
      %{status: status} -> status in @terminal
      nil -> true
    end
  end

  defp reschedule_timer(state) do
    earliest = state.cancel_deadlines |> Map.values() |> Enum.min()

    if is_nil(state.cancel_timer_ref) or state.cancel_timer_at != earliest do
      cancel_timer(state, state.cancel_timer_ref)
      delay = max(earliest - Clock.now_ms(state.clock), 0)
      token = make_ref()
      timer = Clock.send_after(state.clock, self(), {:cancel_grace, token}, delay)
      %{state | cancel_timer_ref: timer, cancel_timer_at: earliest, cancel_timer_token: token}
    else
      state
    end
  end

  defp finish_cancel(%{cancel_started_at: nil} = state) do
    cancel_timer(state, state.cancel_timer_ref)
    %{state | cancel_timer_ref: nil, cancel_timer_at: nil, cancel_timer_token: nil}
  end

  defp finish_cancel(state) do
    cancel_timer(state, state.cancel_timer_ref)
    terminated = state.cancel_terminated

    Telemetry.stop(
      [:subagent, :cancel],
      state.cancel_started_at,
      %{group_id: state.id, root_session_id: state.root_id, outcome: outcome(terminated)},
      %{terminated: terminated}
    )

    state = reply_satisfied_waiters(state)

    %{
      state
      | cancel_timer_ref: nil,
        cancel_timer_at: nil,
        cancel_timer_token: nil,
        cancel_started_at: nil,
        cancel_terminated: 0
    }
  end

  defp outcome(0), do: :settled
  defp outcome(_terminated), do: :terminated

  defp session_reason(_status, {:stalled, _note}), do: :stalled
  defp session_reason(status, _reason), do: status

  defp cancel_timer(_state, nil), do: :ok
  defp cancel_timer(state, timer), do: Clock.cancel(state.clock, timer)
end
