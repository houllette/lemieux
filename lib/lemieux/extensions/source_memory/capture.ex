defmodule Lemieux.Extensions.SourceMemory.Capture do
  @moduledoc """
  Projects a host's approved, committed entries into a source-memory
  index or an episode collection.

  Start this worker in the host's supervision tree and pass its pid as the
  source session's `:subscriber`. Live delivery uses the persisted entry
  event. Only recovery, grouped capture and duplicates need a transcript read.
  The approval callback receives the originating session ID and entry.
  It returns `:skip`, `{:error, reason}`,
  or `{:keep, scope, attributes}` for `Lemieux.Extensions.SourceMemory.Index.put/5`.
  Read and write grants, redaction and tool allowlists belong to the host.

  Pass `tools: ["read"]` to restrict which successful observations reach
  approval, or `tools: []` to admit only user decisions. Omitting this option
  preserves the callback's own allowlist. Use `external: true` for a store of
  host-reconciled events. It requires `"canonical" => true` and verified
  `"attribution"` of `"user"` or `"tool"` in entry metadata, and explicit
  `"authored_ranges"` for user input. Do not forward interim fragments.
  The host attests to these fields before persistence.

  To capture episodes, pass `episodes: writer_grant` in place of `:index`.
  Set `:tools` and `:external` on the `Lemieux.Memory.Episodes` grant.
  The callback now sees each committed boundary. Return `:skip`,
  `{:error, reason}`, `{:keep, attrs, span}` for that entry, or
  `{:episode, attrs, [{entry_id, span}, ...]}` to group one to eight
  ordered sources through that boundary in the same origin. Each source
  must pass admission. The whole group commits before the cursor advances.
  Use a separate subscriber and a shared readiness check if also writing
  to a session index. A failed projection keeps both readers pending.

  To disable new admissions, return `:skip` in the approval policy while
  still processing corrections. Persist that decision by commit interval so
  replay applies the same policy. `Index.forget/3` is independent of admission.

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
  alias Lemieux.Extensions.SourceMemory.Capture.Group
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Memory.Episodes

  @type approve :: (Store.session_id(), Entry.t() ->
                      :skip
                      | {:keep, String.t(), Index.attributes() | [Index.attributes()]}
                      | {:keep, map(), map()}
                      | {:episode, map(), [{String.t(), map()}]}
                      | {:error, term()})

  @doc "Starts a host-owned subscriber with a target, transcript store and approval callback."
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

  @doc """
  Reports the last contiguous acknowledgement. A pending cursor of -1 means
  that even the first entry has yet to be acknowledged. A new or released
  writer has no position.
  """
  @spec position(worker :: GenServer.server(), session :: Store.session_id()) ::
          {:ok, non_neg_integer()} | {:pending, integer()} | :unknown
  def position(worker, session), do: GenServer.call(worker, {:position, session})

  @doc """
  Resolves one authorized batch only after every supplied origin has caught
  up. Pass committed positions from the writers, never the worker's own
  cursor. An origin missing from the grant cannot supply a record.
  """
  @spec lookup(
          worker :: GenServer.server(),
          through :: %{Store.session_id() => non_neg_integer()},
          scope :: String.t(),
          keys :: [String.t()],
          workspace_revision :: String.t() | nil
        ) ::
          {:ok, [Index.evidence()]} | {:error, atom()}
  def lookup(worker, through, scope, keys, revision) when is_map(through) do
    read = &Index.lookup(&1, scope, keys, revision)

    with {:ok, rows} <- read_through(worker, through, read) do
      if Enum.all?(rows, &Map.has_key?(through, &1["session_id"])),
        do: {:ok, rows},
        else: {:error, :not_found}
    end
  end

  @doc false
  @spec references(
          worker :: GenServer.server(),
          origin :: String.t(),
          through :: integer(),
          scope :: String.t(),
          revision :: String.t() | nil
        ) :: {:ok, map()} | {:error, atom()}
  def references(worker, origin, through, scope, revision) do
    read_through(worker, %{origin => through}, &Index.references(&1, origin, scope, revision))
  end

  # The subscriber can notice a gap, release a writer or commit a correction
  # while the index is answering. A read that straddled that change must not
  # publish the earlier result. Ignore activity on unrelated writers.
  defp read_through(worker, through, read) do
    with {:ok, index, _cursor} = before <- GenServer.call(worker, {:index, through}),
         {:ok, _} = result <- read.(index) do
      if GenServer.call(worker, {:index, through}) == before,
        do: result,
        else: {:error, :capture_pending}
    end
  end

  @doc "Replays an authorized source's missing entries and returns the acknowledged sequence."
  @spec recover(worker :: GenServer.server(), session :: Store.session_id()) ::
          {:ok, integer()} | {:error, term()}
  def recover(worker, session), do: GenServer.call(worker, {:recover, session}, :infinity)

  @doc "Releases an unsubscribed writer's in-memory position. Its next use requires recovery."
  @spec release(worker :: GenServer.server(), session :: Store.session_id()) :: :ok
  def release(worker, session), do: GenServer.call(worker, {:release, session})

  @impl true
  def init(opts) do
    with {:ok, opts} <-
           Keyword.validate(opts, [
             :index,
             :episodes,
             :store,
             :approve,
             tools: nil,
             external: false
           ]),
         {module, _state} when is_atom(module) <- opts[:store],
         true <- is_function(opts[:approve], 2) and target?(opts),
         true <- is_boolean(opts[:external]) and valid_tools?(opts[:tools]) do
      {:ok, Map.put(Map.new(opts), :positions, %{})}
    else
      _invalid -> {:stop, :invalid_capture_options}
    end
  end

  defp target?(opts) do
    case {opts[:index], opts[:episodes]} do
      {nil, %Episodes{}} -> is_nil(opts[:tools]) and opts[:external] == false
      {index, nil} -> not is_nil(index)
      _ -> false
    end
  end

  defp valid_tools?(nil), do: true
  defp valid_tools?(names) when is_list(names), do: Enum.all?(names, &is_binary/1)
  defp valid_tools?(_), do: false

  @impl true
  def handle_info({:lemieux, session, {:entry, %Entry{} = entry}}, state) do
    {seq, status} = cursor(state, session)

    cond do
      status == :pending ->
        {:noreply, state}

      entry.seq <= seq ->
        {:noreply, redelivery(state, session, entry, seq)}

      entry.seq != seq + 1 ->
        {:noreply, mark(state, session, seq, :pending)}

      true ->
        case project(state, session, entry, entry.seq) do
          :ok -> {:noreply, mark(state, session, entry.seq, :ready)}
          {:error, _reason} -> {:noreply, mark(state, session, seq, :pending)}
        end
    end
  end

  def handle_info({:lemieux, _session, _other_event}, state), do: {:noreply, state}

  # A duplicate must never run approval again or change an acknowledged
  # identity. Compare against the durable event instead of keeping an
  # unbounded digest history for every skipped entry in this worker.
  defp redelivery(state, session, entry, seq) do
    with {:ok, entries} <- Store.read(state.store, session),
         ^entry <- Enum.at(entries, entry.seq) do
      state
    else
      _ -> mark(state, session, seq, :pending)
    end
  end

  @impl true
  def handle_call({:ready, through}, _from, state), do: {:reply, complete?(state, through), state}

  def handle_call({:position, session}, _from, state) do
    position =
      case Map.get(state.positions, session) do
        nil -> :unknown
        {seq, :ready} -> {:ok, seq}
        {seq, :pending} -> {:pending, seq}
      end

    {:reply, position, state}
  end

  def handle_call({:index, through}, _from, state) do
    if Map.has_key?(state, :index) and not is_nil(state.index) and complete?(state, through) do
      cursor = {self(), Map.take(state.positions, Map.keys(through))}
      {:reply, {:ok, state.index, cursor}, state}
    else
      {:reply, {:error, :capture_pending}, state}
    end
  end

  def handle_call({:release, session}, _from, state),
    do: {:reply, :ok, %{state | positions: Map.delete(state.positions, session)}}

  def handle_call({:recover, session}, _from, state) do
    {cursor, _status} = cursor(state, session)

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
    state = if state[:episodes], do: Map.put(state, :replay, Group.sources(entries)), else: state

    entries
    |> Enum.drop(start + 1)
    |> Enum.reduce_while({:ok, start}, fn entry, {:ok, seq} ->
      case project(state, session, entry, seq + 1) do
        :ok -> {:cont, {:ok, seq + 1}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp project(%{episodes: %Episodes{}} = state, session, entry, position),
    do: Group.project(state, session, entry, position)

  defp project(state, session, entry, position) do
    if Index.eligible?(entry) and canonical?(state, entry) and allowed?(state, entry) do
      case state.approve.(session, entry) do
        :skip ->
          :ok

        {:keep, scope, attrs} ->
          Index.project(state.index, scope, session, entry, attrs, position)

        {:error, _reason} = error ->
          error

        _other ->
          {:error, :invalid_capture_decision}
      end
    else
      :ok
    end
  end

  defp canonical?(%{external: false}, _entry), do: true

  defp canonical?(_, %{
         type: :user,
         meta: %{"canonical" => true, "attribution" => "user", "authored_ranges" => [_ | _]}
       }),
       do: true

  defp canonical?(_, %{type: :tool_result, meta: %{"canonical" => true, "attribution" => "tool"}}),
       do: true

  defp canonical?(_, _), do: false

  defp allowed?(%{tools: nil}, _entry), do: true
  defp allowed?(_, %{type: :user}), do: true
  defp allowed?(state, entry), do: entry.payload["name"] in state.tools

  defp complete?(state, through) do
    map_size(through) > 0 and
      Enum.all?(through, fn {session, required} ->
        {seq, status} = cursor(state, session)
        is_integer(required) and required >= 0 and status == :ready and seq >= required
      end)
  end

  defp cursor(state, session), do: Map.get(state.positions, session, {-1, :ready})
  defp mark(state, session, seq, status), do: put_in(state.positions[session], {seq, status})
end
