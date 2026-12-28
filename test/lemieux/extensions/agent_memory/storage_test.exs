defmodule Lemieux.Extensions.AgentMemory.StorageTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Contract, Entry, Session, Store, Transcript}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir
  @key "test.runner"

  test "disk memory requires a platform with private mode bits and atomic replacement" do
    assert Index.disk_supported?({:unix, :linux})
    assert Index.disk_supported?({:unix, :darwin})
    refute Index.disk_supported?({:win32, :nt})
    assert Index.disk_supported?() == match?({:unix, _}, :os.type())
  end

  test "project reads are lazy and scoped, exact user spans are cited and survive a fresh consumer",
       %{tmp_dir: dir} do
    path = Path.join(dir, "project")
    target = {:project, path}
    refute File.exists?(path)
    assert {:ok, []} = Storage.list(target)
    assert {:error, :not_found} = Storage.recall(target, @key)
    refute File.exists?(path)

    entry = user("For this checkout use mix test.")
    assert {:ok, row} = Storage.put(target, "writer", entry, @key, "mix test")
    assert row["revision"] == Contract.sha256(Entry.encode!(entry))
    assert row["entry_id"] == entry.id
    assert row["session_id"] == "writer"
    assert row["kind"] == "decision"
    assert {:ok, [^row]} = Storage.list(target)
    assert {:ok, ^row} = Task.async(fn -> Storage.recall(target, @key) end) |> Task.await()
    assert {:error, :not_found} = Storage.recall({:project, Path.join(dir, "other")}, @key)
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o700
    [file] = Path.wildcard(Path.join(path, "*.json"))
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
  end

  test "replacement needs the observed entry, a repeated withdrawal never resurrects old text", %{
    tmp_dir: dir
  } do
    target = {:project, Path.join(dir, "memory")}
    first = user("alpha")
    second = user("beta")
    third = user("gamma")
    assert {:ok, a} = store(target, first)
    assert {:ok, ^a} = store(target, first)
    assert {:error, :conflict} = store(target, second)
    assert {:error, :conflict} = store(target, second, "stale")
    assert {:ok, b} = store(target, second, first.id)
    assert {:ok, ^b} = store(target, second, first.id)
    assert {:error, :conflict} = Storage.forget(target, @key, first.id)
    assert :ok = Storage.forget(target, @key, second.id)
    assert :ok = Storage.forget(target, @key, second.id)
    assert {:ok, []} = Storage.list(target)
    assert {:error, :not_found} = Storage.recall(target, @key)
    for entry <- [first, second], do: assert({:error, :withdrawn} = store(target, entry))
    assert {:ok, %{"excerpt" => "gamma"}} = store(target, third)
    assert {:error, :conflict} = Storage.forget(target, @key, second.id)
    [file] = Path.wildcard(Path.join(elem(target, 1), "*.json"))
    refute File.read!(file) =~ "alpha"
    refute File.read!(file) =~ "beta"
  end

  test "a second initializer keeps the winning store only if it is private", %{tmp_dir: dir} do
    path = Path.join(dir, "memory")
    target = {:project, path}
    assert {:ok, row} = store(target, user("winner"))

    # The writer observed a missing directory, then another writer got there
    # first. Never replace its contents or adopt a directory others can read.
    assert :ok = Storage.Project.initialize_directory(path)
    assert {:ok, [^row]} = Storage.list(target)
    File.chmod!(path, 0o755)
    assert {:error, :private_directory_required} = Storage.Project.initialize_directory(path)
    assert File.ls!(dir) == ["memory"]
  end

  test "concurrent independent keys survive and a raced correction has only one winner", %{
    tmp_dir: dir
  } do
    target = {:project, Path.join(dir, "memory")}
    entry = user("use quartz")

    for result <-
          Task.async_stream(1..5, fn n ->
            Storage.put(target, "source", entry, "key.#{n}", "quartz")
          end) do
      assert {:ok, {:ok, %{"excerpt" => "quartz"}}} = result
    end

    assert {:ok, rows} = Storage.list(target)
    assert Enum.map(rows, & &1["key"]) == Enum.map(1..5, &"key.#{&1}")
    {:ok, _} = store(target, entry)

    results =
      ["one", "two"]
      |> Task.async_stream(fn text -> store(target, user(text), entry.id) end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:error, :conflict} in results
  end

  test "exact multi-key recall keeps order and withholds a partial answer", %{tmp_dir: dir} do
    target = {:project, Path.join(dir, "memory")}
    source = user("ruby and sage")

    for color <- ["ruby", "sage"] do
      assert {:ok, _} = Storage.put(target, "writer", source, "color." <> color, color)
    end

    first = "color.sage"
    second = "color.ruby"

    assert {:ok, [%{"key" => ^first}, %{"key" => ^second}]} =
             Storage.lookup(target, [first, second])

    assert {:error, :not_found} = Storage.lookup(target, [first, "missing"])

    for invalid <- [[], [first, first], ["../../outside"], Enum.map(1..9, &to_string/1)] do
      assert {:error, :invalid_key} = Storage.lookup(target, invalid)
    end
  end

  test "a killed writer can be recovered and a busy writer withholds a multi-key snapshot", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "memory")
    target = {:project, path}
    first = user("old")
    assert {:ok, _} = store(target, first)
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        {:ok, _claim} = Store.JSONL.lock(%{dir: path}, "agent-memory")
        File.write!(Path.join(path, ".memory-pending"), "interrupted old secret")
        send(parent, :claimed)
        Process.sleep(:infinity)
      end)

    assert_receive :claimed
    assert {:error, :busy} = Storage.lookup(target, [@key, "missing"])
    assert {:ok, %{"excerpt" => "old"}} = Storage.recall(target, @key)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert :ok = Storage.forget(target, @key, first.id)
    refute File.exists?(Path.join(path, ".memory-pending"))
    assert {:error, :withdrawn} = store(target, first)
  end

  test "record cap counts withdrawn project keys and leaves room to forget at capacity", %{
    tmp_dir: dir
  } do
    target = {:project, Path.join(dir, "memory")}
    source = user("a verified decision")

    for n <- 1..128 do
      {:ok, _} = Storage.put(target, "writer", source, "key.#{n}", "decision")
    end

    assert {:error, :capacity} = Storage.put(target, "writer", source, "key.129", "decision")
    assert :ok = Storage.forget(target, "key.1", source.id)
    assert {:error, :capacity} = Storage.put(target, "writer", source, "key.129", "decision")
    updated = user("new decision")

    assert {:ok, %{"excerpt" => "new decision"}} =
             Storage.put(target, "writer", updated, "key.1", "new decision")
  end

  test "one unreadable slot vetoes the whole parallel inventory", %{tmp_dir: dir} do
    path = Path.join(dir, "mémoire partagée")
    target = {:project, path}
    source = user("a verified decision")
    keys = Enum.map(1..33, &"key.#{&1}")

    for key <- keys do
      assert {:ok, _} = Storage.put(target, "writer", source, key, "decision")
    end

    assert {:ok, rows} = Storage.list(target)
    assert Enum.map(rows, & &1["key"]) == Enum.sort(keys)

    # Preserve the exact bytes, filename and digest. Following the link
    # or dropping a failed batch would return a plausible inventory.
    [file | _] = Path.wildcard(Path.join(path, "*.json"))
    saved = Path.join(dir, "saved")
    File.rename!(file, saved)
    File.ln_s!(saved, file)
    assert {:error, :invalid_document} = Storage.list(target)
    File.rm!(file)
    File.rename!(saved, file)
    File.chmod!(file, 0o640)
    assert {:error, :invalid_document} = Storage.list(target)
    File.chmod!(file, 0o600)
    assert {:ok, ^rows} = Storage.list(target)
  end

  test "invalid spans, key and ineligible origins cannot write persistent records", %{
    tmp_dir: dir
  } do
    target = {:project, Path.join(dir, "memory")}

    for entry <- [
          Entry.new(:assistant, %{"text" => "hello"}),
          Entry.new(:user, %{"text" => "hello", "source" => "notification"}),
          Entry.new(:user, %{"text" => "hello"}, meta: %{"synthetic" => true}),
          Entry.new(:tool_result, %{"name" => "read", "output" => "hello"})
        ] do
      assert {:error, _} = Storage.put(target, "source", entry, @key, "hello")
    end

    for {key, text} <- [
          {"../escape", "abc"},
          {@key, "made up"},
          {@key, String.duplicate("a", 513)}
        ] do
      assert {:error, _} = Storage.put(target, "source", user("abc"), key, text)
    end

    refute File.exists?(elem(target, 1))
  end

  test "a symlink or corrupt document fails closed and never gets overwritten", %{tmp_dir: dir} do
    linked = Path.join(dir, "symlink")
    path = LemieuxTest.Paths.new_directory!(dir, "memory")
    File.chmod!(path, 0o700)
    File.ln_s!(path, linked)
    assert {:error, _} = store({:project, linked}, user("secret"))
    assert File.ls!(path) == []

    target = {:project, path}
    assert {:ok, _} = store(target, user("private"))
    [file] = Path.wildcard(Path.join(path, "*.json"))
    File.write!(file, "{}")
    assert {:error, _} = Storage.list(target)
    assert {:error, _} = Storage.recall(target, @key)
    assert {:error, _} = store(target, user("replacement"))
    assert File.read!(file) == "{}"
  end

  test "an idle operator edit, withdrawal or prune keeps the current fork boundary", %{
    tmp_dir: dir
  } do
    runtime = :"idle_memory_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    store = Store.JSONL.new(dir)

    opts = [
      supervisor: runtime,
      store: store,
      model: "test:scripted",
      provider: Scripted.new([Scripted.complete("Ready.")])
    ]

    {:ok, session} = Lemieux.start_session(opts)
    assert {:ok, %{session_id: id}} = Session.await(session, "Start.")
    target = {:session, session}
    assert {:ok, row} = Storage.set(target, "cart", "Use cart 17 today.")

    assert {:ok, fork} = Transcript.fork(store, id)
    assert {:ok, child} = Lemieux.resume_session([resume: fork] ++ opts)
    assert {:ok, []} = Storage.list({:session, child})
    :ok = GenServer.stop(child)
    assert {:ok, [^row]} = Storage.list(target)

    assert :ok = Storage.forget(target, "cart", row["entry_id"])
    assert {:ok, _} = Transcript.fork(store, id)
    assert :ok = Storage.prune(target)
    :ok = GenServer.stop(session)
    assert {:ok, fork} = Transcript.fork(store, id)
    assert {:ok, entries} = Store.read(store, fork)
    assert :ok = Transcript.validate(entries)

    assert [:extension_state, :extension_state, :extension_state, :fork] ==
             Enum.map(Enum.take(entries, -4), & &1.type)
  end

  test "session documents survive resume and a fork sees only its own notes", %{tmp_dir: dir} do
    runtime = :"storage_test_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    store = Store.JSONL.new(dir)

    opts = [
      supervisor: runtime,
      store: store,
      model: "test:scripted",
      tools: [],
      system: nil,
      provider: Scripted.new([Scripted.complete("Recorded."), Scripted.complete("Done.")])
    ]

    {:ok, writer} = Lemieux.start_session(opts)
    {:ok, result} = Session.await(writer, "Keep this for this session.")
    source = Enum.find(result.entries, &(&1.type == :user))
    id = Session.id(writer)
    assert {:ok, row} = Storage.put({:session, writer}, id, source, @key, "this session")
    assert {:error, _} = Storage.put({:session, writer}, "other", source, "other", "session")
    # The completed turn includes the extension checkpoint before its fork boundary.
    {:ok, result} = Session.await(writer, "Continue.")

    {:ok, fork} =
      Transcript.fork(
        store,
        id,
        List.last(Enum.filter(result.entries, &(&1.type == :assistant))).id
      )

    GenServer.stop(writer)
    {:ok, resumed} = Lemieux.resume_session([resume: id] ++ opts)
    {:ok, child} = Lemieux.resume_session([resume: fork] ++ opts)
    assert {:ok, ^row} = Storage.recall({:session, resumed}, @key)
    assert {:ok, []} = Storage.list({:session, child})
    assert {:error, :not_found} = Storage.recall({:session, child}, @key)
  end

  test "only successful read observations stay session-local and carry their original revision",
       %{tmp_dir: dir} do
    runtime = :"storage_test_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    File.write!(Path.join(dir, "guide.txt"), "current profile is rose")
    tools = [Lemieux.Tools.Read]

    plan = [
      Scripted.tool_call("read1", "read", %{"path" => "guide.txt"}),
      Scripted.complete("OK.")
    ]

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        store: Store.JSONL.new(Path.join(dir, "sessions")),
        provider: Scripted.new(plan),
        model: "test:scripted",
        cwd: dir,
        tools: tools,
        system: nil
      )

    {:ok, result} = Session.await(session, "Read guide.txt")
    source = Enum.find(result.entries, &(&1.type == :tool_result))
    id = result.session_id
    assert {:ok, row} = Storage.put({:session, session}, id, source, "profile", "rose")
    assert row["kind"] == "observation" and row["workspace_revision"] == "session:" <> id
    assert row["path"] == "guide.txt"
    assert row["tool"] == "read" and row["revision"] == Contract.sha256(Entry.encode!(source))

    assert {:error, :invalid_source} =
             Storage.put({:project, Path.join(dir, "memory")}, id, source, "profile", "rose")
  end

  defp user(text), do: Entry.new(:user, %{"text" => text})

  defp store(target, entry, previous \\ nil),
    do: Storage.put(target, "writer", entry, @key, entry.payload["text"], previous)

  test "pruning frees keys and history without admitting stale deliveries", %{tmp_dir: dir} do
    runtime = :"storage_test_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        store: Store.JSONL.new(dir),
        provider: Scripted.new([]),
        model: "test:scripted"
      )

    id = Session.id(session)

    for target <- [{:project, Path.join(dir, "index")}, {:session, session}] do
      old = user("blue")
      assert {:ok, _} = Storage.put(target, id, old, @key, "blue")
      assert :ok = Storage.forget(target, @key, old.id)
      assert {:ok, _} = Storage.set(target, "active", "green")

      assert {:ok, %{"withdrawn" => 1, "active" => 1, "available" => before}} =
               Storage.status(target)

      assert :ok = Storage.prune(target)

      assert {:ok, %{"withdrawn" => 0, "active" => 1, "available" => after_prune}} =
               Storage.status(target)

      assert after_prune == before + 1
      assert {:error, :withdrawn} = Storage.put(target, id, old, @key, "blue")
      assert {:ok, %{"origin" => "operator"}} = Storage.set(target, @key, "red")
    end
  end

  test "time limits run from the original source, even when capture is delayed", %{tmp_dir: dir} do
    target = {:project, Path.join(dir, "project")}
    entry = Entry.new(:user, %{"text" => "blue"}, at: DateTime.add(DateTime.utc_now(), -3600))
    assert {:error, :expired} = Storage.put(target, "writer", entry, @key, "blue", nil, 10)
    assert {:ok, []} = Storage.list(target)
    assert {:ok, first} = Storage.put(target, "writer", entry, @key, "blue", nil, 7200)
    assert first["expires_at"] == DateTime.to_unix(entry.at) + 7200
    assert {:ok, ^first} = Storage.put(target, "writer", entry, @key, "blue", nil, 7200)
  end
end
