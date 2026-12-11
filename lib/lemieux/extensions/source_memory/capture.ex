defmodule Lemieux.Extensions.SourceMemory.Capture do
  @moduledoc """
  Projects a host's approved, committed entries into a source-memory index.

  Start this worker in the host's supervision tree and pass its pid as the
  source session's `:subscriber`. Live delivery uses the persisted entry
  event and does no transcript reads. The approval callback receives the
  originating session ID and entry. It returns `:skip`, `{:error, reason}`,
  or `{:keep, scope, attributes}` for `Lemieux.Extensions.SourceMemory.Index.put/5`.
  Read and write grants, redaction and tool allowlists belong to the host.

  A different session can prepare a request before the source's events have
  arrived here. At handoff, retain the committed sequence(s) from the writing
  session(s). Check `ready?/2` against those positions when authorizing recall.
  A missing event, failed write or worker restart withholds readiness. The
  authorize callback can return `{:error, :capture_pending}` and let the turn
  proceed without memory.

  On recovery, subscribe to live events first and call `recover/2` with each
  authorized source session. Recovery can reread a complete transcript. The
  index accepts redelivery, preserves forget markers, and the worker resumes
  live capture after the recovered tail. Copied fork prefixes belong to their
  original session. Only the suffix following the last fork marker is eligible.
  After unsubscribing from a completed writer, call `release/2` to drop its
  in-memory position. Recover the writer again if it resumes.
  """
  use GenServer

  alias Lemieux.{Entry, Store, Transcript}
  alias Lemieux.Extensions.SourceMemory.Index

  @type approve :: (Store.session_id(), Entry.t() ->
                      :skip
                      | {:keep, String.t(), Index.attributes() | [Index.attributes()]}
                      | {:error, term()})

  @doc "Starts a host-owned subscriber with an index, transcript store and approval callback."
  @spec start_link(options :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {server, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, server)
  end

  @doc "Reports whether all supplied committed positions have been projected without gaps."
  @spec ready?(
          worker :: GenServer.server(),
          through :: %{Store.session_id() => non_neg_integer()}
        ) ::
          boolean()
  def ready?(worker, through) when is_map(through), do: GenServer.call(worker, {:ready, through})

  @doc "Replays an authorized source's missing entries and returns the acknowledged sequence."
  @spec recover(worker :: GenServer.server(), session :: Store.session_id()) ::
          {:ok, integer()} | {:error, term()}
  def recover(worker, session), do: GenServer.call(worker, {:recover, session}, :infinity)

  @doc "Releases an unsubscribed writer's in-memory position. Its next use requires recovery."
  @spec release(worker :: GenServer.server(), session :: Store.session_id()) :: :ok
  def release(worker, session), do: GenServer.call(worker, {:release, session})

  @impl true
  def init(opts) do
    with {:ok, opts} <- Keyword.validate(opts, [:index, :store, :approve]),
         {module, _state} when is_atom(module) <- opts[:store],
         approve when is_function(approve, 2) <- opts[:approve],
         index when not is_nil(index) <- opts[:index] do
      {:ok, %{index: index, store: opts[:store], approve: approve, positions: %{}}}
    else
      _invalid -> {:stop, :invalid_capture_options}
    end
  end

  @impl true
  def handle_info({:lemieux, session, {:entry, %Entry{} = entry}}, state) do
    {seq, status} = position(state, session)

    cond do
      entry.seq <= seq or status == :pending ->
        {:noreply, state}

      entry.seq != seq + 1 ->
        {:noreply, mark(state, session, seq, :pending)}

      true ->
        case project(state, session, entry) do
          :ok -> {:noreply, mark(state, session, entry.seq, :ready)}
          {:error, _reason} -> {:noreply, mark(state, session, seq, :pending)}
        end
    end
  end

  def handle_info({:lemieux, _session, _other_event}, state), do: {:noreply, state}

  @impl true
  def handle_call({:ready, through}, _from, state) do
    ready =
      map_size(through) > 0 and
        Enum.all?(through, fn {session, required} ->
          {seq, status} = position(state, session)
          is_integer(required) and required >= 0 and status == :ready and seq >= required
        end)

    {:reply, ready, state}
  end

  def handle_call({:release, session}, _from, state),
    do: {:reply, :ok, %{state | positions: Map.delete(state.positions, session)}}

  def handle_call({:recover, session}, _from, state) do
    {cursor, _status} = position(state, session)

    with {:ok, entries} <- Store.read(state.store, session),
         :ok <- Transcript.validate(entries),
         {:ok, seq} <- replay(state, session, entries, cursor) do
      {:reply, {:ok, seq}, mark(state, session, seq, :ready)}
    else
      {:error, reason} -> {:reply, {:error, reason}, mark(state, session, cursor, :pending)}
    end
  end

  defp replay(_state, _session, entries, cursor) when cursor >= length(entries),
    do: {:error, :transcript_shortened}

  defp replay(state, session, entries, cursor) do
    # A fork marker is in the durable prefix before a resumed session starts
    # emitting live events. Never reattribute that history to the child.
    # Old unlinked transcripts can have seq=0 on every entry. The runtime
    # assigns the next live sequence by physical position when resuming them.
    last_fork = Enum.find_index(Enum.reverse(entries), &(&1.type == :fork))
    start = if last_fork, do: max(cursor, length(entries) - 1 - last_fork), else: cursor

    entries
    |> Enum.drop(start + 1)
    |> Enum.reduce_while({:ok, start}, fn entry, {:ok, seq} ->
      case project(state, session, entry) do
        :ok -> {:cont, {:ok, seq + 1}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp project(state, session, entry) do
    if Index.eligible?(entry) do
      case state.approve.(session, entry) do
        :skip -> :ok
        {:keep, scope, attrs} -> Index.put(state.index, scope, session, entry, attrs)
        {:error, _reason} = error -> error
        _other -> {:error, :invalid_capture_decision}
      end
    else
      :ok
    end
  end

  defp position(state, session), do: Map.get(state.positions, session, {-1, :ready})
  defp mark(state, session, seq, status), do: put_in(state.positions[session], {seq, status})
end
