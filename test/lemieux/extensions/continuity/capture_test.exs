defmodule Lemieux.Extensions.Continuity.CaptureTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ContinuityFixtures

  alias Lemieux.{Contract, Entry, Session, Store, Transcript}
  alias Lemieux.Extensions.SourceMemory.{Capture, Index}
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir
  setup :setup_host

  defmodule PausedIndex do
    @moduledoc false

    # Pause between the readiness check and the real index read.
    @spec whereis_name({index :: pid(), owner :: pid()}) :: pid()
    def whereis_name({index, owner}) do
      send(owner, {:looking_up, self()})

      receive do
        :read -> index
      after
        :timer.minutes(1) -> exit(:timeout)
      end
    end
  end

  test "one committed authored occurrence is indexed without a tool or a model decision", c do
    parent = self()
    text = c.original <> "\n" <> c.original
    range = [byte_size(c.original) + 1, byte_size(c.original)]

    approve = fn _, entry ->
      send(parent, {:approved, entry.id})
      {:keep, c.scope, %{key: c.key, excerpt: c.original, range: range}}
    end

    {worker, index} = capture(c, approve)
    {session, provider} = open(c, answers(1), subscriber: worker)
    source = say(session, text, authored_ranges: [range])
    [request] = Scripted.requests(provider)
    assert request.tools == []
    assert injected(request) == []
    id = source.id
    assert_receive {:approved, ^id}
    deliver(worker, c.id, source)
    assert {:ok, [row]} = lookup(worker, c, source.seq)
    refute_received {:approved, ^id}
    assert row["entry_id"] == id
    assert row["session_id"] == c.id
    assert row["range"] == range
    assert row["revision"] == Contract.sha256(Entry.encode!(source))
    assert row["position"] == source.seq
    assert row["occurred_at"] == DateTime.to_iso8601(source.at)
    assert row["attribution"] == "user"

    assert {:error, :invalid_record} =
             Index.put(index, c.other, c.id, source, %{
               key: c.key,
               excerpt: c.original,
               range: [0, byte_size(c.original)]
             })

    assert :ok = Session.unsubscribe(session, worker)
    assert :ok = Capture.release(worker, c.id)
    assert :unknown = Capture.position(worker, c.id)
    assert {:error, :capture_pending} = lookup(worker, c, source.seq)
    GenServer.stop(session)
  end

  test "external approval sees only canonical authored users and allowlisted original observations",
       c do
    parent = self()
    user = %{"canonical" => true, "attribution" => "user", "authored_ranges" => [[0, 5]]}
    tool = %{"canonical" => true, "attribution" => "tool"}
    observed = %{"name" => "read", "output" => c.observation}

    approve = fn _, entry ->
      send(parent, {:seen, entry.type, entry.id})

      case entry.type do
        :user ->
          {:keep, c.scope, %{key: c.key, excerpt: "amber"}}

        :tool_result ->
          {:keep, c.scope, %{key: "result", excerpt: c.observation, workspace_revision: "rev"}}
      end
    end

    {worker, index} = capture(c, approve, external: true, tools: ["read"])

    skipped = [
      {:user, %{"text" => "amber"}, %{}},
      {:user, %{"text" => "amber"}, %{user | "canonical" => false}},
      {:user, %{"text" => "amber"}, %{user | "attribution" => "assistant"}},
      {:user, %{"text" => "amber"}, Map.put(user, "synthetic", true)},
      {:user, %{"text" => "amber"}, Map.delete(user, "authored_ranges")},
      {:user, %{"text" => "amber"}, %{user | "authored_ranges" => []}},
      {:assistant, %{"text" => "amber"}, %{"played" => false}},
      {:compaction, %{"summary" => "amber"}, user},
      {:tool_result, observed, user},
      {:tool_result, %{observed | "name" => "agent_memory"}, tool},
      {:tool_result, %{observed | "name" => "bash"}, tool},
      {:tool_result, Map.put(observed, "error", true), tool},
      {:tool_result, Map.put(observed, "metadata", %{"evidence_origin" => "derived"}), tool}
    ]

    entries =
      chain(
        skipped ++ [{:user, %{"text" => "amber attached"}, user}, {:tool_result, observed, tool}]
      )

    :ok = Store.append(c.store, c.id, entries)
    last = List.last(entries)
    assert {:ok, position} = Capture.recover(worker, c.id)
    assert position == last.seq
    assert {:ok, ^position} = Capture.position(worker, c.id)
    assert_receive {:seen, :user, user_id}
    assert user_id == Enum.at(entries, -2).id
    assert_receive {:seen, :tool_result, result_id}
    assert result_id == last.id
    refute_received {:seen, _, _}

    assert {:ok, [%{"attribution" => "tool", "kind" => "observation"}]} =
             Index.lookup(index, c.scope, ["result"], "rev")

    assert {:error, :stale} = Index.lookup(index, c.scope, ["result"], "wrong")
  end

  test "two projects with job 17 require both the matching scope and the authorized writer", c do
    grants = %{c.id => c.scope, c.other_id => c.other}

    {worker, _} =
      capture(c, fn origin, entry ->
        {:keep, Map.fetch!(grants, origin), %{key: c.key, excerpt: entry.payload["text"]}}
      end)

    for {origin, text} <- [{c.id, c.original}, {c.other_id, c.other_constraint}] do
      {writer, _} = open(c, answers(1), id: origin, subscriber: worker)
      source = say(writer, text)

      assert {:ok, [row]} =
               Capture.lookup(worker, %{origin => source.seq}, grants[origin], [c.key], nil)

      assert row["entry_id"] == source.id
      assert row["excerpt"] == text
      GenServer.stop(writer)
    end

    assert {:error, :not_found} = Capture.lookup(worker, %{c.id => 0}, c.other, [c.key], nil)

    assert {:error, :not_found} =
             Capture.lookup(worker, %{c.other_id => 0}, c.scope, [c.key], nil)
  end

  test "a gap holds back the entire grant until the correction is acknowledged, regardless of occurrence time",
       c do
    first = Entry.new(:user, %{"text" => c.original})

    change =
      Entry.new(:user, %{"text" => c.corrected},
        seq: 1,
        parent: first,
        at: DateTime.add(first.at, -1)
      )

    last = Entry.new(:assistant, %{"text" => "ok"}, parent: change, seq: 2)
    :ok = Store.append(c.store, c.id, [first, change, last])
    {worker, index} = capture(c, decisions(c, first))
    deliver(worker, c.id, first)
    assert {:ok, 0} = Capture.position(worker, c.id)
    assert {:error, :capture_pending} = lookup(worker, c, 1)
    deliver(worker, c.id, last)
    assert {:pending, 0} = Capture.position(worker, c.id)
    assert {:error, :capture_pending} = lookup(worker, c, 0)
    assert {:ok, 2} = Capture.recover(worker, c.id)
    assert {:ok, [row]} = lookup(worker, c, 2)
    assert row["entry_id"] == change.id
    assert row["revision"] == Contract.sha256(Entry.encode!(change))

    for scope <- [c.other, "tenant-2/project-a/conversation-a"] do
      assert {:error, :not_found} = Capture.lookup(worker, %{c.id => 2}, scope, [c.key], nil)
    end

    assert {:ok, fork} = Transcript.fork(c.store, c.id)
    assert {:ok, 3} = Capture.recover(worker, fork)
    assert {:error, :not_found} = Capture.lookup(worker, %{fork => 3}, c.scope, [c.key], nil)
    assert {:ok, [_, _]} = Index.list(index, c.scope)
  end

  test "recovery after write before acknowledgement is idempotent, including a withdrawn correction",
       c do
    [first, change] =
      chain([{:user, %{"text" => c.original}, %{}}, {:user, %{"text" => c.corrected}, %{}}])

    :ok = Store.append(c.store, c.id, [first, change])
    index = start_supervised!(Index)
    approve = decisions(c, first)
    # The durable write succeeded but this replacement worker has no cursor.
    {:keep, scope, attrs} = approve.(c.id, first)
    :ok = Index.put(index, scope, c.id, first, attrs)
    opts = [index: index, store: c.store, approve: approve]
    worker = start_supervised!({Capture, opts})
    assert {:error, :capture_pending} = lookup(worker, c, 1)
    assert {:ok, 1} = Capture.recover(worker, c.id)
    assert {:ok, [row]} = lookup(worker, c, 1)
    assert row["entry_id"] == change.id
    assert :ok = Index.forget(index, c.scope, change.id)
    stop_supervised!(Capture)
    replacement = start_supervised!({Capture, opts})
    assert {:ok, 1} = Capture.recover(replacement, c.id)
    assert {:error, :not_found} = lookup(replacement, c, 1)
    changed = %{change | payload: %{"text" => c.corrected <> "!"}}

    assert {:error, :source_changed} =
             Index.put(index, scope, c.id, changed, %{key: c.key, excerpt: c.corrected})

    deliver(replacement, c.id, changed)
    refute Capture.ready?(replacement, %{c.id => 1})
    assert {:ok, 1} = Capture.recover(replacement, c.id)
  end

  test "a disabled admission policy can still correct and withdraw an existing key", c do
    [first, unapproved, change] =
      chain(
        for text <- [c.original, c.unrelated, c.corrected], do: {:user, %{"text" => text}, %{}}
      )

    :ok = Store.append(c.store, c.id, [first, unapproved, change])
    approve = decisions(c, first)

    {worker, index} =
      capture(c, fn origin, entry ->
        if entry.seq == 1, do: :skip, else: approve.(origin, entry)
      end)

    assert {:ok, 2} = Capture.recover(worker, c.id)
    assert {:ok, [row]} = lookup(worker, c, 2)
    assert row["excerpt"] == c.corrected
    assert {:ok, [_, _]} = Index.list(index, c.scope)
    assert :ok = Index.forget(index, c.scope, change.id)
    assert {:error, :not_found} = lookup(worker, c, 2)
  end

  test "a full projection cannot acknowledge or expose a failed correction", c do
    [first, change] =
      chain([{:user, %{"text" => c.original}, %{}}, {:user, %{"text" => c.corrected}, %{}}])

    :ok = Store.append(c.store, c.id, [first, change])
    index = start_supervised!({Index, max_records: 1})

    worker =
      start_supervised!({Capture, index: index, store: c.store, approve: decisions(c, first)})

    deliver(worker, c.id, first)
    deliver(worker, c.id, change)
    assert {:pending, 0} = Capture.position(worker, c.id)
    assert {:error, :capacity} = Capture.recover(worker, c.id)
    assert {:error, :capture_pending} = lookup(worker, c, 0)
    assert :ok = Index.forget(index, c.scope, first.id)
  end

  test "a gap noticed during an outstanding read withholds the stale result", c do
    [first, change, later] =
      chain(for text <- [c.original, c.corrected, c.task], do: {:user, %{"text" => text}, %{}})

    :ok = Store.append(c.store, c.id, [first, change, later])
    index = start_supervised!(Index)
    :ok = Index.put(index, c.scope, c.id, first, %{key: c.key, excerpt: c.original})
    paused = {:via, PausedIndex, {index, self()}}

    worker =
      start_supervised!({Capture, index: paused, store: c.store, approve: fn _, _ -> :skip end})

    deliver(worker, c.id, first)
    assert {:ok, 0} = Capture.position(worker, c.id)
    reading = Task.async(fn -> lookup(worker, c, first.seq) end)
    assert_receive {:looking_up, reader}
    deliver(worker, c.id, later)
    assert {:pending, 0} = Capture.position(worker, c.id)
    send(reader, :read)
    assert {:error, :capture_pending} = Task.await(reading)
  end

  defp capture(c, approve, opts \\ []) do
    index = start_supervised!(Index)

    worker =
      start_supervised!({Capture, [index: index, store: c.store, approve: approve] ++ opts})

    {worker, index}
  end

  defp decisions(c, first) do
    fn _, entry ->
      parents = if entry.id == first.id, do: [], else: [first.id]
      {:keep, c.scope, %{key: c.key, excerpt: entry.payload["text"], supersedes: parents}}
    end
  end

  defp deliver(worker, origin, entry), do: send(worker, {:lemieux, origin, {:entry, entry}})

  defp lookup(worker, c, position),
    do: Capture.lookup(worker, %{c.id => position}, c.scope, [c.key], nil)

  defp chain(rows) do
    rows
    |> Enum.with_index()
    |> Enum.reduce([], fn {{type, payload, meta}, seq}, entries ->
      [Entry.new(type, payload, meta: meta, seq: seq, parent: List.first(entries)) | entries]
    end)
    |> Enum.reverse()
  end
end
