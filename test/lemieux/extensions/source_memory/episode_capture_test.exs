defmodule Lemieux.Extensions.SourceMemory.EpisodeCaptureTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Entry, Store, Transcript}
  alias Lemieux.Extensions.SourceMemory.{Capture, Index}
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Local

  @moduletag :tmp_dir

  defmodule Paused do
    @behaviour Episodes.Backend

    @impl true
    def apply_event({server, observer}, scope, event) do
      :ok = Local.apply_event(server, scope, event)
      send(observer, {:committed, self()})

      receive do
        :continue -> :ok
      after
        :timer.minutes(1) -> {:error, :interrupted}
      end
    end

    @impl true
    def search(_, _, _), do: {:error, :denied}
    @impl true
    def fetch(_, _, _, _), do: {:error, :denied}
    @impl true
    def references(_, _, _), do: {:error, :denied}
  end

  setup %{tmp_dir: dir} do
    store = Store.JSONL.new(Path.join(dir, "events"))
    path = Path.join(dir, "episodes")
    opts = [path: path, scope: "owner"]
    server = start_supervised!({Local, opts})
    writer = grant({Local, server})
    first = Entry.new(:user, %{"text" => "export amber PRIVATE"})

    second =
      Entry.new(:tool_result, %{"name" => "verify", "output" => "passed PRIVATE"},
        seq: 1,
        parent: first
      )

    done = Entry.new(:assistant, %{"content" => []}, seq: 2, parent: second)
    :ok = Store.append(store, "writer", [first, second, done])

    %{
      store: store,
      path: path,
      server: server,
      opts: opts,
      writer: writer,
      first: first,
      second: second,
      done: done
    }
  end

  test "a host groups earlier approvals at a committed boundary, including on replay", c do
    worker = start_supervised!({Capture, opts(c, c.writer, grouping(c))})
    deliver(worker, c.first)
    deliver(worker, c.second)
    assert Capture.ready?(worker, %{"writer" => 1})
    assert {:ok, []} = Episodes.search(c.writer, %{task: "job"})
    deliver(worker, c.done)
    assert Capture.ready?(worker, %{"writer" => 2})
    assert {:ok, [a, b]} = Episodes.search(c.writer, %{task: "job"})
    assert a["entry_id"] == c.first.id and b["entry_id"] == c.second.id

    assert {:ok, [%{"excerpt" => "export amber"}, %{"excerpt" => "passed"}]} =
             Episodes.fetch(c.writer, [a, b])

    assert {:error, _} = Capture.lookup(worker, %{"writer" => 2}, "owner", ["key"], nil)

    assert :ok = Capture.release(worker, "writer")
    assert {:ok, 2} = Capture.recover(worker, "writer")
    assert {:ok, [^a, ^b]} = Episodes.search(c.writer, %{task: "job"})
    assert {:ok, fork} = Transcript.fork(c.store, "writer", c.done.id)
    assert {:ok, 3} = Capture.recover(worker, fork)
    assert {:ok, -1, %{}} = Episodes.references(c.writer, fork)
    assert :ok = Episodes.prune(c.writer, %{"writer" => 1})
    assert :ok = Capture.release(worker, "writer")
    assert {:ok, 2} = Capture.recover(worker, "writer")
    assert {:ok, []} = Episodes.search(c.writer, %{task: "job"})
  end

  test "interruption after the atomic commit leaves an unacknowledged cursor and one contribution",
       c do
    paused = grant({Paused, {c.server, self()}})
    {:ok, worker} = Capture.start_link(opts(c, paused, grouping(c)))
    Process.unlink(worker)
    monitor = Process.monitor(worker)
    for entry <- [c.first, c.second, c.done], do: deliver(worker, entry)
    assert_receive {:committed, ^worker}
    assert {:ok, [a, b]} = Episodes.search(c.writer, %{task: "job"})
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    stop_supervised!(Local)
    reopened = grant({Local, start_supervised!({Local, c.opts})})
    replacement = start_supervised!({Capture, opts(c, reopened, grouping(c))})
    reader = %{reopened | ready: fn -> Capture.ready?(replacement, %{"writer" => 2}) end}
    assert {:error, :capture_pending} = Episodes.search(reader, %{task: "job"})
    assert {:ok, 2} = Capture.recover(replacement, "writer")
    assert {:ok, [^a, ^b]} = Episodes.search(reader, %{task: "job"})
    assert [_] = Path.wildcard(Path.join(c.path, "*.episode"))
  end

  test "a future source or a gap cannot be acknowledged as successful capture", c do
    future = fn _, _ -> {:episode, %{id: "invalid"}, [{c.second.id, outcome()}]} end
    worker = start_supervised!({Capture, opts(c, c.writer, future)})
    deliver(worker, c.first)
    assert {:pending, -1} = Capture.position(worker, "writer")
    assert {:error, _} = Capture.recover(worker, "writer")
    assert {:ok, []} = Episodes.search(c.writer, %{id: "invalid"})
    stop_supervised!(Capture)
    worker = start_supervised!({Capture, opts(c, c.writer, grouping(c))})
    deliver(worker, c.second)
    assert {:pending, -1} = Capture.position(worker, "writer")
    assert {:ok, 2} = Capture.recover(worker, "writer")
    assert {:ok, [_, _]} = Episodes.search(c.writer, %{task: "job"})
  end

  test "a dual projection withholds both reads until the failed writer catches up", c do
    index = start_supervised!(Index)
    decision = %{kind: :decision, excerpt: "export amber"}

    capture = fn _, entry ->
      if entry.id == c.first.id,
        do: {:keep, "owner", %{key: "export", excerpt: decision.excerpt}},
        else: :skip
    end

    approve = fn _, entry ->
      if entry.id == c.first.id, do: {:keep, %{id: "export"}, decision}, else: :skip
    end

    session = start_supervised!({Capture, store: c.store, index: index, approve: capture})
    history = start_supervised!({Capture, opts(c, c.writer, approve)}, id: :history)
    through = %{"writer" => 2}
    ready = fn -> Capture.ready?(history, through) and Capture.ready?(session, through) end
    reader = %{c.writer | ready: ready}

    local = fn ->
      if ready.(), do: Capture.lookup(session, through, "owner", ["export"], nil), else: :pending
    end

    assert {:ok, 2} = Capture.recover(session, "writer")
    pending = Path.join(c.path, ".episodes.pending")
    File.write!(pending, "interrupted")
    assert {:error, :eexist} = Capture.recover(history, "writer")
    assert {:pending, -1} = Capture.position(history, "writer")
    assert :pending = local.()
    assert {:error, :capture_pending} = Episodes.search(reader, %{id: "export"})
    File.rm!(pending)
    assert {:ok, 2} = Capture.recover(history, "writer")
    assert {:ok, [_]} = local.()
    assert {:ok, [_]} = Episodes.search(reader, %{id: "export"})
  end

  test "a cutoff cannot acknowledge a partially pruned group that includes a new correction", c do
    assert :ok = Episodes.prune(c.writer, %{"writer" => 0})
    worker = start_supervised!({Capture, opts(c, c.writer, grouping(c))})
    assert {:error, :partially_pruned} = Capture.recover(worker, "writer")
    refute Capture.ready?(worker, %{"writer" => 2})
    assert {:ok, []} = Episodes.search(c.writer, %{task: "job"})
  end

  test "a legacy source retains its original digest and physical replay position", c do
    first = Entry.new(:user, %{"text" => "first"})
    second = Entry.new(:user, %{"text" => "second"})
    :ok = Store.append(c.store, "legacy", [first, second])

    approve = fn _, entry ->
      {:keep, %{id: entry.id}, %{kind: :dialogue, excerpt: entry.payload["text"]}}
    end

    worker = start_supervised!({Capture, opts(c, c.writer, approve)})
    assert {:ok, 1} = Capture.recover(worker, "legacy")
    assert :ok = Episodes.prune(c.writer, %{"legacy" => 0})
    assert {:ok, [pin]} = Episodes.search(c.writer, %{kind: :dialogue})
    assert pin["entry_id"] == second.id
    assert pin["source_revision"] == Lemieux.Contract.sha256(Entry.encode!(second))
  end

  defp grouping(c) do
    fn _, entry ->
      if entry.id == c.done.id do
        {:episode, %{id: "event", task: "job"},
         [
           {c.first.id, %{kind: :decision, excerpt: "export amber"}},
           {c.second.id, outcome()}
         ]}
      else
        :skip
      end
    end
  end

  defp outcome, do: %{kind: :outcome, workspace_revision: "v1", excerpt: "passed"}
  defp opts(c, writer, approve), do: [store: c.store, episodes: writer, approve: approve]
  defp deliver(worker, entry), do: send(worker, {:lemieux, "writer", {:entry, entry}})

  defp grant(backend) do
    {:ok, grant} =
      Episodes.new(
        backend: backend,
        scope: "owner",
        epoch: "v1",
        authorize: fn _, _ -> :allow end,
        tools: ["verify"]
      )

    grant
  end
end
