defmodule Lemieux.Memory.Episodes.JournalTest do
  use ExUnit.Case, async: true

  alias Lemieux.Entry
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Local
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "history")

    %{
      path: path,
      opts: [scope: "scope", path: path],
      head: Path.join(path, "episodes.json"),
      pending: Path.join(path, ".episodes.pending")
    }
  end

  test "a private directory holds one scope and a single writer", c do
    File.mkdir!(c.path)
    File.chmod!(c.path, 0o755)
    assert {:error, {:private_directory_required, _}} = start_supervised({Local, c.opts})
    assert Bitwise.band(File.stat!(c.path).mode, 0o777) == 0o755
    File.chmod!(c.path, 0o700)
    reader = open(c.opts)
    assert {:ok, _} = put(reader, 1)
    assert {:error, {{:locked, _}, _}} = start_supervised({Local, c.opts}, id: :second)

    for file <- [c.head | files(c)] do
      assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
      refute File.read!(file) =~ "PRIVATE"
    end

    stop_supervised!(Local)

    assert {:error, {:invalid_episode_journal, _}} =
             start_supervised({Local, Keyword.put(c.opts, :scope, "other")})

    assert {:ok, [_]} = Episodes.search(open(c.opts), %{task: "job"})
  end

  test "another terminal staging its lock cannot look like journal corruption", c do
    reader = open(c.opts)
    assert {:ok, _} = put(reader, 1)
    stop_supervised!(Local)

    # Freeze a second claimant between writing its temporary file and
    # linking it into place. The current reader must leave that file alone.
    state = %{dir: c.path}
    assert {:ok, lock} = JSONL.lock(state, "episodes")
    holder = File.read!(lock.path)
    assert :ok = JSONL.unlock(state, "episodes", lock)
    staging = lock.path <> "." <> lock.token
    File.write!(staging, holder)
    assert {:ok, [_]} = Episodes.search(open(c.opts), %{task: "job"})
    assert File.read!(staging) == holder
    stop_supervised!(Local)

    File.rename!(staging, staging <> ".extra")
    assert JSONL.staged_lock?(lock, Path.basename(staging))
    refute JSONL.staged_lock?(lock, Path.basename(staging) <> ".extra")
    assert {:error, {:invalid_episode_journal, _}} = start_supervised({Local, c.opts})
    File.rm!(staging <> ".extra")

    File.ln_s!(c.head, staging)
    assert {:error, {:invalid_episode_journal, _}} = start_supervised({Local, c.opts})
    File.rm!(staging)
    assert {:ok, [_]} = Episodes.search(open(c.opts), %{task: "job"})
  end

  test "an interrupted writer leaves only its last committed withdrawal visible", c do
    {:ok, server} = Local.start_link(c.opts)
    Process.unlink(server)
    monitor = Process.monitor(server)
    reader = grant(server)
    source = source(1)
    assert {:ok, revision} = Episodes.put(reader, %{id: "event"}, [source])
    assert {:ok, _} = Episodes.summarize(reader, revision, %{text: "derived", generator: "v1"})
    assert :ok = Episodes.forget(reader, revision)
    [marker] = files(c)
    refute File.read!(marker) =~ "approved"
    refute File.read!(marker) =~ "derived"
    orphan = Path.join(c.path, String.duplicate("f", 64) <> ".episode")
    File.write!(orphan, "unpublished")
    File.write!(c.pending, "interrupted manifest")
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^server, :killed}
    assert {:error, :unavailable} = Episodes.search(reader, %{id: "event"})
    reopened = open(c.opts)
    refute File.exists?(c.pending)
    refute File.exists?(orphan)
    assert {:ok, ^revision} = Episodes.put(reopened, %{id: "event"}, [source])
    assert {:ok, []} = Episodes.search(reopened, %{id: "event"})
  end

  test "an uncommitted batch cannot replace a previously acknowledged value", c do
    writer = open(c.opts)
    assert {:ok, rev} = put(writer, 0)
    assert {:ok, [original]} = Episodes.search(writer, %{task: "job"})
    attrs = %{id: "event-0", task: "job", supersedes: [rev]}
    batch = [source(1), source(2)]
    File.write!(c.pending, "uncommitted")
    assert {:error, :eexist} = Episodes.put(writer, attrs, batch)
    assert {:ok, [^original]} = Episodes.search(writer, %{task: "job"})
    stop_supervised!(Local)
    reader = open(c.opts)
    assert {:ok, [^original]} = Episodes.search(reader, %{task: "job"})
    assert {:ok, _} = Episodes.put(reader, attrs, batch)
    assert {:ok, [_, _]} = Episodes.search(reader, %{task: "job"})
    assert {:error, :stale} = Episodes.fetch(reader, [original])
  end

  test "a failed manifest replacement discards staged batches and retains the old files", c do
    writer = open(c.opts)
    assert {:ok, _} = put(writer, 0)
    [committed] = files(c)
    File.rename!(c.head, c.head <> ".saved")
    File.mkdir!(c.head)
    assert {:error, _} = put(writer, 1)
    assert files(c) == [committed]
    File.rmdir!(c.head)
    File.rename!(c.head <> ".saved", c.head)
    stop_supervised!(Local)
    assert {:ok, [%{"episode_id" => "event-0"}]} = Episodes.search(open(c.opts), %{task: "job"})
  end

  test "corrupt, missing and symlinked documents never create an empty replacement", c do
    grant = open(c.opts)
    assert {:ok, _} = put(grant, 0)
    stop_supervised!(Local)
    [record] = files(c)

    for file <- [record, c.head] do
      bytes = File.read!(file)
      File.write!(file, "{}")
      assert {:error, {:invalid_episode_journal, _}} = start_supervised({Local, c.opts})
      assert File.read!(file) == "{}"
      File.rm!(file)
      assert {:error, {:invalid_episode_journal, _}} = start_supervised({Local, c.opts})
      refute File.exists?(file)
      File.write!(file <> ".saved", bytes)
      File.chmod!(file <> ".saved", 0o600)
      File.ln_s!(file <> ".saved", file)
      assert {:error, {:invalid_episode_journal, _}} = start_supervised({Local, c.opts})
      File.rm!(file)
      File.rename!(file <> ".saved", file)
    end

    assert {:ok, [_]} = Episodes.search(open(c.opts), %{task: "job"})
  end

  test "a lost manifest cannot silently discard the only remaining replay cutoff", c do
    reader = open(c.opts)
    assert {:ok, _} = put(reader, 0)
    assert :ok = Episodes.prune(reader, %{"origin" => 0})
    assert files(c) == []
    stop_supervised!(Local)
    bytes = File.read!(c.head)
    File.rm!(c.head)
    assert {:error, {:invalid_episode_journal, _}} = start_supervised({Local, c.opts})
    File.write!(c.head, bytes)
    File.chmod!(c.head, 0o600)
    assert {:error, :pruned} = put(open(c.opts), 0)
  end

  test "recovery enforces capacity and rebuilds filtered word postings under current permissions",
       c do
    reader = open(c.opts)
    for n <- 1..32, do: assert({:ok, _} = put(reader, n))
    stop_supervised!(Local)

    assert {:error, {:capacity, _}} =
             start_supervised({Local, Keyword.put(c.opts, :max_records, 31)})

    reopened = open(c.opts)
    denied = %{reopened | authorize: fn _, _ -> :deny end}
    assert {:error, :unauthorized} = Episodes.search(denied, %{task: "job"})
    at = DateTime.to_unix(~U[2026-11-03 00:00:00Z]) + 16

    assert {:ok, [%{"episode_id" => "event-16"}]} =
             Episodes.search(reopened, %{
               task: "job",
               text: "approved",
               tags: ["even"],
               from: at,
               to: at + 1
             })

    assert :ok = Episodes.prune(reopened, %{"origin" => 31})
    stop_supervised!(Local)
    final = open(Keyword.put(c.opts, :max_records, 1))
    assert {:ok, [%{"episode_id" => "event-32"}]} = Episodes.search(final, %{task: "job"})
    assert {:error, :pruned} = put(final, 31)
  end

  defp files(c), do: Path.wildcard(Path.join(c.path, "*.episode"))
  defp open(opts), do: grant(start_supervised!({Local, opts}))

  defp grant(pid) do
    {:ok, grant} =
      Episodes.new(
        backend: {Local, pid},
        scope: "scope",
        epoch: "epoch",
        authorize: fn _, _ -> :allow end
      )

    grant
  end

  defp put(writer, n) do
    tag = if rem(n, 2) == 0, do: "even", else: "odd"
    Episodes.put(writer, %{id: "event-#{n}", task: "job", tags: [tag]}, [source(n)])
  end

  defp source(n) do
    at = DateTime.add(~U[2026-11-03 00:00:00Z], n)
    entry = Entry.new(:user, %{"text" => "approved #{n} PRIVATE"}, seq: n, at: at)
    {"origin", entry, %{kind: :dialogue, excerpt: "approved #{n}"}}
  end
end
