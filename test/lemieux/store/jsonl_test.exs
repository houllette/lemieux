defmodule Lemieux.Store.JSONLTest do
  use ExUnit.Case, async: true

  alias Lemieux.Entry
  alias Lemieux.Store
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    %{store: JSONL.new(tmp_dir)}
  end

  describe "append/3 and read/2" do
    test "append then read returns entries in order", %{store: store} do
      first = Entry.new(:user, %{"text" => "one"})
      second = Entry.new(:assistant, %{"content" => []}, parent: first)

      :ok = Store.append(store, "s1", [first])
      :ok = Store.append(store, "s1", [second])

      assert Store.read(store, "s1") == {:ok, [first, second]}
    end

    test "the tail check and append share one raw descriptor on existing transcripts", %{
      store: store,
      tmp_dir: dir
    } do
      first = Entry.new(:user, %{"text" => "start"})
      entries = for n <- 1..3, do: Entry.new(:user, %{"text" => "new #{n}"})
      :ok = Store.append(store, "s1", [first])
      trace = :trace.session_create(__MODULE__, self(), [])

      try do
        for op <- [:open, :pread, :write, :close] do
          :trace.function(trace, {:file, op, :_}, true, [])
        end

        task =
          Task.async(fn ->
            :trace.process(trace, self(), true, [:call, :arity])
            Store.append(store, "s1", entries)
          end)

        owner = task.pid
        assert :ok = Task.await(task)
        ref = :trace.delivered(trace, :all)
        assert_receive {:trace_delivered, _, ^ref}
        assert_received {:trace, ^owner, :call, {:file, :open, 2}}
        assert_received {:trace, ^owner, :call, {:file, :pread, 3}}
        assert_received {:trace, ^owner, :call, {:file, :write, 2}}
        assert_received {:trace, ^owner, :call, {:file, :close, 1}}
        refute_received {:trace, ^owner, :call, {:file, :open, 2}}
      after
        :trace.session_destroy(trace)
      end

      assert File.read!(Path.join(dir, "s1.jsonl")) ==
               Enum.map_join([first | entries], &(Entry.encode!(&1) <> "\n"))
    end

    test "a batch is appended in the order given", %{store: store} do
      entries = for n <- 1..5, do: Entry.new(:user, %{"text" => "#{n}"})

      :ok = Store.append(store, "s1", entries)

      assert {:ok, ^entries} = Store.read(store, "s1")
    end

    test "read on an unknown session returns {:error, :not_found}", %{store: store} do
      assert Store.read(store, "nope") == {:error, :not_found}
    end

    test "entries survive reopening the store", %{store: store, tmp_dir: tmp_dir} do
      entry = Entry.new(:user, %{"text" => "durable"})
      :ok = Store.append(store, "s1", [entry])

      assert Store.read(JSONL.new(tmp_dir), "s1") == {:ok, [entry]}
    end

    test "keeping one field does not retain the full transcript binary", %{store: store} do
      text = String.duplicate("abc", 50)
      first = Entry.new(:user, %{"text" => text})
      large = Entry.new(:user, %{"text" => String.duplicate("雪", 700_000)})
      last = Entry.new(:user, %{"text" => "tail"})
      :ok = Store.append(store, "s1", [first, large, last])

      assert {:ok, [^first, ^large, ^last] = entries} = Store.read(store, "s1")
      assert :binary.referenced_byte_size(hd(entries).payload["text"]) <= 1_048_576
    end

    test "blank lines, split records and an unterminated tail preserve order", %{
      store: store,
      tmp_dir: dir
    } do
      head = Entry.new(:user, %{"text" => "a"})
      tail = Entry.new(:user, %{"text" => String.duplicate("雪", 401_000)})
      path = Path.join(dir, "s1.jsonl")
      File.write!(path, ["\n", Entry.encode!(head), "\n\n", Entry.encode!(tail)])
      assert Store.read(store, "s1") == {:ok, [head, tail]}

      File.write!(
        path,
        ["\n\n", ~s({"v":2,"payload":{"text":"), String.duplicate("x", 1_100_000)],
        [:append]
      )

      assert Store.read(store, "s1") == {:ok, [head, tail]}
    end

    test "newlines just before, on and after a chunk boundary keep all entries", %{
      store: store,
      tmp_dir: dir
    } do
      empty = Entry.new(:user, %{"text" => ""})
      size = byte_size(Entry.encode!(empty))
      last = Entry.new(:user, %{"text" => "end"})

      for offset <- -1..1 do
        text = String.duplicate("x", 1_048_576 + offset - size)
        first = %{empty | payload: %{"text" => text}}
        path = Path.join(dir, "s1.jsonl")
        File.write!(path, [Entry.encode!(first), "\n", Entry.encode!(last), "\n"])
        assert Store.read(store, "s1") == {:ok, [first, last]}
      end
    end

    test "only an incomplete entry can be discarded on repair", %{store: store, tmp_dir: dir} do
      first = Entry.new(:user, %{"text" => "start"})
      next = Entry.new(:user, %{"text" => "new"}, parent: first, seq: 1)
      valid = next |> Entry.encode!() |> JSON.decode!()

      for line <- [
            JSON.encode!(%{valid | "v" => 999}),
            JSON.encode!(%{valid | "type" => "future"}),
            JSON.encode!(%{valid | "at" => "not a timestamp"}),
            "{bad json}",
            "["
          ] do
        id = Lemieux.ID.generate()
        :ok = Store.append(store, id, [first])
        path = Path.join(dir, id <> ".jsonl")
        File.write!(path, line, [:append])
        original = File.read!(path)

        assert {:error, {:unreadable, ^id, _}} = Store.read(store, id)
        assert {:error, _} = Store.append(store, id, [next])
        assert File.read!(path) == original

        File.write!(path, "\n", [:append])
        assert {:error, {:unreadable, ^id, _}} = Store.read(store, id)
      end
    end

    test "a torn multibyte character beyond the first tail chunk is recoverable", %{
      store: store,
      tmp_dir: dir
    } do
      first = Entry.new(:user, %{"text" => "start"})
      next = Entry.new(:user, %{"text" => "new"}, parent: first, seq: 1)
      :ok = Store.append(store, "s1", [first])
      partial = ~s({"payload":{"text":") <> String.duplicate("a", 70_000) <> <<0xE2, 0x98>>
      File.write!(Path.join(dir, "s1.jsonl"), partial, [:append])
      assert Store.read(store, "s1") == {:ok, [first]}
      assert :ok = Store.append(store, "s1", [next])
      assert Store.read(store, "s1") == {:ok, [first, next]}
    end

    test "a missing compacted value is unreadable", %{store: store} do
      ref = %{"$sha256" => String.duplicate("0", 64)}
      orphan = %{Entry.new(:request, %{"system" => ref}) | v: Entry.compacted_version()}
      :ok = Store.append(store, "s1", [orphan])
      assert {:error, {:unreadable, "s1", reason}} = Store.read(store, "s1")
      assert reason =~ "reference"
    end

    test "a torn final append does not hide the committed prefix", %{
      store: store,
      tmp_dir: tmp_dir
    } do
      entry = Entry.new(:user, %{"text" => "committed"})
      :ok = Store.append(store, "s1", [entry])
      :ok = File.write(Path.join(tmp_dir, "s1.jsonl"), ~s({"v":1,"payload":), [:append])

      assert Store.read(store, "s1") == {:ok, [entry]}
    end

    # The half of surviving a torn tail that a read cannot do: the next append
    # used to land on the end of the fragment, making one corrupt line in the
    # committed prefix, and the session that had survived the crash was lost to
    # resume one entry later.
    test "an append after a torn tail cuts the fragment and stays readable", %{
      store: store,
      tmp_dir: tmp_dir
    } do
      committed = Entry.new(:user, %{"text" => "committed"})
      later = Entry.new(:assistant, %{"content" => []}, parent: committed)
      :ok = Store.append(store, "s1", [committed])
      :ok = File.write(Path.join(tmp_dir, "s1.jsonl"), ~s({"v":2,"payload":{"te), [:append])

      :ok = Store.append(store, "s1", [later])

      assert Store.read(store, "s1") == {:ok, [committed, later]}
      assert File.read!(Path.join(tmp_dir, "s1.jsonl")) |> String.ends_with?("\n")
    end

    test "a whole entry that only lost its newline is kept, not cut", %{
      store: store,
      tmp_dir: tmp_dir
    } do
      first = Entry.new(:user, %{"text" => "first"})
      unterminated = Entry.new(:user, %{"text" => "written, newline lost"})
      later = Entry.new(:user, %{"text" => "after the crash"})
      :ok = Store.append(store, "s1", [first])
      :ok = File.write(Path.join(tmp_dir, "s1.jsonl"), Entry.encode!(unterminated), [:append])

      # A read already returns it, so a resumed session is building on it.
      assert Store.read(store, "s1") == {:ok, [first, unterminated]}

      :ok = Store.append(store, "s1", [later])

      assert Store.read(store, "s1") == {:ok, [first, unterminated, later]}
    end

    test "a file that is one torn line is cut back to nothing, then appended", %{
      store: store,
      tmp_dir: tmp_dir
    } do
      File.mkdir_p!(tmp_dir)
      File.write!(Path.join(tmp_dir, "s1.jsonl"), ~s({"v":2,"id":"half))
      entry = Entry.new(:user, %{"text" => "fresh"})

      :ok = Store.append(store, "s1", [entry])

      assert Store.read(store, "s1") == {:ok, [entry]}
    end

    # A torn tail is the one corruption an append can produce, so it is
    # tolerated. Anything in the committed prefix is somebody else's file
    # format, and the difference between "I skipped part of this" and "I
    # cannot read this" is a conversation with a hole in the middle.
    test "corruption in the committed prefix is an error, not a shorter transcript", %{
      store: store,
      tmp_dir: tmp_dir
    } do
      :ok = Store.append(store, "s1", [Entry.new(:user, %{"text" => "committed"})])
      :ok = File.write(Path.join(tmp_dir, "s1.jsonl"), ~s({"v":7,"id":"x"}\n), [:append])
      :ok = Store.append(store, "s1", [Entry.new(:user, %{"text" => "later"})])

      assert {:error, {:unreadable, "s1", reason}} = Store.read(store, "s1")
      assert reason =~ "7"
    end

    # `read/2`'s contract is `{:ok, _} | {:error, _}`. An escaping exception
    # made every caller's error handling a lie, and the caller that mattered
    # was `lmx --resume`, which answered a person with a stacktrace.
    test "an unreadable transcript never raises out of read/2", %{
      store: store,
      tmp_dir: tmp_dir
    } do
      File.mkdir_p!(tmp_dir)
      File.write!(Path.join(tmp_dir, "s1.jsonl"), "not json at all\nnor this\n")

      assert {:error, {:unreadable, "s1", _reason}} = Store.read(store, "s1")
    end

    test "appending nothing is a no-op that does not create a session", %{store: store} do
      assert Store.append(store, "s1", []) == :ok
      assert Store.read(store, "s1") == {:error, :not_found}
    end

    test "sessions do not bleed into each other", %{store: store} do
      mine = Entry.new(:user, %{"text" => "mine"})
      yours = Entry.new(:user, %{"text" => "yours"})

      :ok = Store.append(store, "s1", [mine])
      :ok = Store.append(store, "s2", [yours])

      assert Store.read(store, "s1") == {:ok, [mine]}
      assert Store.read(store, "s2") == {:ok, [yours]}
    end
  end

  describe "list_sessions/1" do
    test "returns session ids, oldest first", %{store: store} do
      for id <- ["01J0000000000000000000000B", "01J0000000000000000000000A"] do
        :ok = Store.append(store, id, [Entry.new(:user, %{"text" => id})])
      end

      assert Store.list_sessions(store) ==
               {:ok, ["01J0000000000000000000000A", "01J0000000000000000000000B"]}
    end

    test "is empty when nothing has been written", %{store: store} do
      assert Store.list_sessions(store) == {:ok, []}
    end

    test "ignores files that are not transcripts", %{store: store, tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "README.md"), "not a session")

      assert Store.list_sessions(store) == {:ok, []}
    end
  end

  describe "lock/2 and unlock/3" do
    test "a claim is exclusive while its holder lives", %{store: store, tmp_dir: tmp_dir} do
      assert {:ok, lock} = Store.lock(store, "s1")

      contender = Task.async(fn -> Store.lock(store, "s1") end)
      assert {:error, {:locked, holder}} = Task.await(contender)
      assert holder["os_pid"] == System.pid()
      assert holder["path"] == Path.join(tmp_dir, "s1.lock")
      refute Map.has_key?(holder, "token")

      :ok = Store.unlock(store, "s1", lock)
      assert {:ok, _again} = Store.lock(store, "s1")
    end

    test "a disappearing lock exhausts retries without deleting another claim", %{
      store: store,
      tmp_dir: dir
    } do
      # A dangling link gives every attempt the same race. The name is
      # taken at link time, but reading the holder returns :enoent.
      path = Path.join(dir, "s1.lock")
      File.ln_s!("absent", path)

      assert {:error, :lock_contended} = Store.lock(store, "s1")
      assert File.read_link!(path) == "absent"
      assert File.ls!(dir) == ["s1.lock"]
    end

    test "a successor arriving during stale lock recovery keeps its claim", %{store: store} do
      writer = Task.async(fn -> Store.lock(store, "s1") end)
      ref = Process.monitor(writer.pid)
      assert {:ok, %{path: path}} = Task.await(writer)
      assert_receive {:DOWN, ^ref, :process, _, _}
      stale = File.read!(path)
      File.rm!(path)

      assert {:ok, successor} = Store.lock(store, "s1")
      contents = File.read!(path)
      File.rename!(path, path <> ".next")

      # Opening the FIFO pairs with the first read. Replace its name before
      # returning the stale contents, so only the re-read sees the successor.
      script = """
      import os, signal, sys
      path, stale = sys.argv[1:]
      signal.alarm(60)
      os.mkfifo(path)
      print("ready", flush=True)
      with open(path, "w") as first_read:
          os.replace(path + ".next", path)
          first_read.write(stale)
      """

      port =
        Port.open({:spawn_executable, System.find_executable("python3")}, [
          :binary,
          :exit_status,
          {:line, 100},
          args: ["-c", script, path, stale]
        ])

      assert_receive {^port, {:data, {:eol, "ready"}}}
      assert {:error, {:locked, %{"path" => ^path}}} = Store.lock(store, "s1")
      assert_receive {^port, {:exit_status, 0}}
      assert File.read!(path) == contents
      assert :ok = Store.unlock(store, "s1", successor)
    end

    test "a claim whose holder process died is taken over", %{store: store} do
      owner = self()

      holder =
        spawn(fn ->
          send(owner, {:claimed, Store.lock(store, "s1")})
          receive do: (:exit -> :ok)
        end)

      assert_receive {:claimed, {:ok, _lock}}
      ref = Process.monitor(holder)
      send(holder, :exit)
      assert_receive {:DOWN, ^ref, :process, ^holder, _reason}

      assert {:ok, _taken_over} = Store.lock(store, "s1")
    end

    test "a claim from a process on this machine that has exited is taken over", %{
      store: store,
      tmp_dir: tmp_dir
    } do
      {pid, 0} = System.cmd("sh", ["-c", "echo $$"])
      write_lock(tmp_dir, "s1", %{"os_pid" => String.trim(pid), "node" => "elsewhere@host"})

      assert {:ok, _lock} = Store.lock(store, "s1")
    end

    test "a claim from another host is refused, because it cannot be checked", %{
      store: store,
      tmp_dir: tmp_dir
    } do
      write_lock(tmp_dir, "s1", %{"host" => "some-other-machine", "os_pid" => "1"})

      assert {:error, {:locked, %{"host" => "some-other-machine"}}} = Store.lock(store, "s1")
    end

    test "releasing a claim that was taken over leaves the successor's in place", %{
      store: store,
      tmp_dir: tmp_dir
    } do
      {:ok, stale} = Store.lock(store, "s1")
      {pid, 0} = System.cmd("sh", ["-c", "echo $$"])
      write_lock(tmp_dir, "s1", %{"os_pid" => String.trim(pid), "node" => "elsewhere@host"})
      {:ok, _successor} = Store.lock(store, "s1")

      :ok = Store.unlock(store, "s1", stale)

      assert File.exists?(Path.join(tmp_dir, "s1.lock"))
    end

    test "a store without the callbacks claims nothing and releases nothing" do
      store = {Lemieux.Store.JSONLTest.Plain, :state}

      assert Store.lock(store, "s1") == {:ok, nil}
      assert Store.unlock(store, "s1", nil) == :ok
    end

    test "lock files are not listed as sessions", %{store: store} do
      {:ok, _lock} = Store.lock(store, "s1")

      assert Store.list_sessions(store) == {:ok, []}
    end
  end

  defmodule Plain do
    @moduledoc false
    @behaviour Lemieux.Store

    @impl true
    def append(_state, _id, _entries), do: :ok
    @impl true
    def read(_state, _id), do: {:error, :not_found}
    @impl true
    def list_sessions(_state), do: {:ok, []}
  end

  defp write_lock(dir, id, fields) do
    {:ok, host} = :inet.gethostname()

    holder =
      Map.merge(
        %{
          "token" => "t",
          "host" => List.to_string(host),
          "process" => "<0.1.0>",
          "since" => "2026-09-28T00:00:00Z"
        },
        fields
      )

    File.mkdir_p!(dir)
    File.write!(Path.join(dir, id <> ".lock"), JSON.encode!(holder))
  end

  describe "session ids that are not ids" do
    test "a path separator in a session id is refused rather than escaping the directory",
         %{store: store} do
      # The session id reaches this store from a CLI argument, so treating it
      # as a filename without checking is a directory traversal.
      assert {:error, {:invalid_session_id, _}} = Store.append(store, "../escape", [])
      assert {:error, {:invalid_session_id, _}} = Store.read(store, "../escape")
      assert {:error, {:invalid_session_id, _}} = Store.read(store, "sub/dir")
    end
  end
end
