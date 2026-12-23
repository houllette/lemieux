defmodule Lemieux.Session.Core do
  @moduledoc false

  alias Lemieux.Compaction
  alias Lemieux.Entry
  alias Lemieux.Session.Accounting
  alias Lemieux.Session.Diagnostics
  alias Lemieux.Session.Questions
  alias Lemieux.Session.State
  alias Lemieux.Session.Subscribers
  alias Lemieux.Store
  alias Lemieux.Transcript.Dedup

  # Requests without an automatic threshold compaction after one fails,
  # doubling per consecutive failure up to the last.
  @compaction_backoff [2, 4, 8, 16, 32]

  @doc "Lists the deferred questions and parked calls waiting for a response."
  @spec pending(state :: State.t()) :: [map()]
  def pending(state) do
    Questions.pending(state) ++
      Enum.map(state.parked, fn {call_id, waiting} ->
        %{call_id: call_id, kind: waiting.kind, payload: waiting.payload}
      end)
  end

  @doc "Checks whether the session is still performing work."
  @spec busy?(state :: State.t()) :: boolean()
  def busy?(state), do: status(state) == :busy

  @doc "Reports whether a turn or pending work keeps the session busy."
  @spec status(state :: State.t()) :: :idle | :busy
  def status(%{window_lookup: %{waiting?: true}}), do: :busy

  def status(%{
        turn: nil,
        wave: %{tool_tasks: tasks},
        compaction: %{compacting: nil},
        hook_task: nil,
        document_request: nil,
        mcp_wait: nil,
        subagent_groups: groups
      })
      when map_size(tasks) == 0 and map_size(groups) == 0,
      do: :idle

  def status(_state), do: :busy

  @doc "Returns the complete transcript in chronological order."
  @spec entries(state :: State.t()) :: [Lemieux.Entry.t()]
  def entries(state), do: Enum.reverse(state.reversed_entries)

  # Evidence records describe the conversation but are not part of it. The
  # provider adapter would drop them, yet leaving their large manifests in
  # context accounting or compaction would still charge and cut based on bytes
  # the model can never see.
  #
  # A partial answer kept from a retried request is the same kind of record:
  # what the model had said when the stream died, for a reader, never for the
  # model, which is answering the same request again. Dropped here as well as
  # by `Lemieux.Compaction.applied/2` so a host's own compaction cannot resend it.
  @doc "Excludes audit records and abandoned partial replies from model-facing history."
  @spec behavior_entries(state :: State.t()) :: [Lemieux.Entry.t()]
  def behavior_entries(state) do
    Enum.reduce(state.reversed_entries, [], fn entry, kept ->
      if entry.type in [:harness_snapshot, :run_evidence, :guidance] or Compaction.partial?(entry),
        do: kept,
        else: [entry | kept]
    end)
  end

  # The grouped parts of the state — `Lemieux.Session.State` says which and
  # why — are written through these so a pipeline reads as one step, and a
  # misspelt key still fails at the struct rather than growing the map.
  @doc "Updates one field of the session's compaction state."
  @spec put_compaction(state :: State.t(), key :: atom(), value :: term()) :: State.t()
  def put_compaction(state, key, value),
    do: %{state | compaction: %{state.compaction | key => value}}

  @doc "Clears the stored compaction failure and retry threshold."
  @spec forget_compaction_failures(state :: State.t()) :: State.t()
  def forget_compaction_failures(state),
    do: %{state | compaction: %{state.compaction | last_failure: nil, failures: 0, retry_at: nil}}

  @doc "Delays automatic compaction after another failed summary."
  @spec back_off_compaction(state :: State.t()) :: State.t()
  def back_off_compaction(state), do: back_off_compaction(state, state.compaction.failures + 1)

  # A summary that left the next request still over the threshold freed
  # nothing, and the next one would free nothing either: what stays is the
  # session's own instructions, its tools and a summary, none of which a cut
  # can shrink. The doubling a failed summary gets would summarise again
  # three, eight and seventeen requests later — minutes each on a local
  # model — so this goes straight to the longest wait. A successful summary,
  # a clear, a model change or a new served window forgets it; a window
  # stated by a refusal does not (`Catalog.learn_window/2`).
  @doc "Defers another automatic summary after one that freed too little space."
  @spec back_off_ineffective_compaction(state :: State.t()) :: State.t()
  def back_off_ineffective_compaction(state),
    do:
      back_off_compaction(
        state,
        max(state.compaction.failures + 1, length(@compaction_backoff))
      )

  defp back_off_compaction(state, failures) do
    wait = Enum.at(@compaction_backoff, failures - 1, List.last(@compaction_backoff))

    %{
      state
      | compaction: %{
          state.compaction
          | failures: failures,
            retry_at: state.request_count + wait
        }
    }
  end

  @doc "Updates one field of the active tool wave."
  @spec put_wave(state :: State.t(), key :: atom(), value :: term()) :: State.t()
  def put_wave(state, key, value), do: %{state | wave: %{state.wave | key => value}}

  @doc "Updates one field of the current evidence record."
  @spec put_evidence(state :: State.t(), key :: atom(), value :: term()) :: State.t()
  def put_evidence(state, key, value),
    do: %{state | evidence: %{state.evidence | key => value}}

  @doc "Drops the saved harness assembly after a catalog change."
  @spec forget_assembly(state :: State.t()) :: State.t()
  def forget_assembly(state),
    do:
      put_evidence(
        state,
        :harness_context,
        Map.delete(state.evidence.harness_context, "assembly")
      )

  @doc "Clears the session's tool wave state."
  @spec forget_wave(state :: State.t()) :: State.t()
  def forget_wave(state),
    do: %{
      state
      | wave: %{state.wave | last_wave: nil, repeats: 0, recent_calls: [], review_until: nil}
    }

  @doc "Clears the context recovery attempt and its original failure."
  @spec forget_context_recovery(state :: State.t()) :: State.t()
  def forget_context_recovery(state) do
    %{
      state
      | compaction: %{
          state.compaction
          | context_recovery_attempted?: false,
            context_recovery_reason: nil
        }
    }
  end

  @doc "Appends a transcript entry with the default persistence options."
  @spec append(state :: State.t(), entry :: {atom(), map(), map() | nil}) :: State.t()
  def append(state, {type, payload, usage}) do
    append(state, {type, payload, usage}, [])
  end

  @doc "Persists one ordered entry and updates the session's in-memory history."
  @spec append(state :: State.t(), entry :: {atom(), map(), map() | nil}, opts :: keyword()) ::
          State.t()
  def append(state, {type, payload, usage}, opts) do
    parent = List.first(state.reversed_entries)

    entry =
      Entry.new(
        type,
        payload,
        Keyword.merge(opts, parent: parent, usage: usage, seq: state.next_seq)
      )

    # A session that cannot write its transcript has nothing left to promise —
    # resume, fork and replay are all reads over this file. Crashing is louder
    # than continuing with a log that has a hole in it, and the entries
    # already written are still on disk.
    # What is written may refer to large values written before; what is kept
    # in memory, and sent to subscribers, is always the whole entry.
    {entry, stored, writer} = stored_form(entry, state.transcript_writer)

    case Store.append(state.store, state.id, [stored]) do
      :ok ->
        %{
          state
          | reversed_entries: [entry | state.reversed_entries],
            transcript_writer: writer,
            next_seq: state.next_seq + 1,
            request_count: state.request_count + if(Accounting.request?(entry), do: 1, else: 0)
        }
        |> Diagnostics.observe(entry)
        |> emit({:entry, entry})

      {:error, reason} ->
        raise "lemieux: could not persist an entry to session #{state.id}: #{inspect(reason)}"
    end
  end

  defp stored_form(entry, nil), do: {entry, entry, nil}
  defp stored_form(entry, writer), do: Dedup.append(entry, writer)

  @doc "Broadcasts an event to session subscribers and returns the unchanged state."
  @spec emit(state :: State.t(), event :: term()) :: State.t()
  def emit(state, event) do
    Subscribers.broadcast(state.subscribers, state.id, event)
    state
  end
end
