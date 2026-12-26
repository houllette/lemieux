defmodule Lemieux.Tool.FileStateTest do
  use ExUnit.Case, async: true

  alias Lemieux.Tool.FileState

  setup do
    runtime = :"lemieux_file_state_test_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    %{
      context: %{
        cwd: "/work",
        session: self(),
        session_id: "01FILESTATE#{System.unique_integer([:positive])}",
        supervisor: runtime
      }
    }
  end

  test "records what the session has seen, by absolute path", %{context: context} do
    assert FileState.seen(context, "a.txt") == :unseen

    :ok = FileState.record(context, "a.txt", FileState.fingerprint("one"))

    assert FileState.seen(context, "/work/a.txt") == {:ok, FileState.fingerprint("one")}
    assert FileState.seen(context, "./a.txt") == {:ok, FileState.fingerprint("one")}
  end

  test "two first reads keep both fingerprints in the same session record", %{context: context} do
    # Hold the session's supervisor until both readers have missed the lookup.
    # Each must record its file even if the other one starts the process.
    supervisor = Lemieux.Supervisor.background_supervisor(context.supervisor)
    trace = :trace.session_create(__MODULE__, self(), [])
    :ok = :sys.suspend(supervisor)

    tasks =
      try do
        for path <- ["a", "b"] do
          task =
            Task.async(fn ->
              :trace.process(trace, self(), true, [:send])
              FileState.record(context, path, FileState.fingerprint(path))
            end)

          reader = task.pid
          assert_receive {:trace, ^reader, :send, {:"$gen_call", _, {:start_child, _}}, _}
          task
        end
      after
        :sys.resume(supervisor)
        :trace.session_destroy(trace)
      end

    assert [:ok, :ok] = Task.await_many(tasks)

    for path <- ["a", "b"] do
      assert FileState.seen(context, path) == {:ok, FileState.fingerprint(path)}
    end
  end

  test "a context without a session is untracked" do
    assert FileState.seen(%{cwd: "/work"}, "a.txt") == :untracked
    assert FileState.record(%{cwd: "/work"}, "a.txt", "f") == :ok
  end

  test "the record ends with the session", %{context: context} do
    session = spawn(fn -> receive do: (:stop -> :ok) end)
    context = %{context | session: session}

    :ok = FileState.record(context, "a.txt", "f")

    [{pid, _value}] =
      Registry.lookup(background_registry(context), {FileState, context.session_id})

    ref = Process.monitor(pid)

    # A monitor is in place only once the record has received it, and Erlang
    # orders signals per sender, not causally: the session's exit could reach
    # the record before this monitor did, and the monitor then answered
    # :noproc for a record that had ended exactly as it should (9 times in
    # 72,000 rounds under load, none with this call). A call to the record
    # behind the monitor settles it, and shows the record is still there while
    # the session lives.
    assert FileState.seen(context, "a.txt") == {:ok, "f"}

    send(session, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    registry = background_registry(context)
    key = {FileState, context.session_id}
    LemieuxTest.Sync.unregistered(registry, key)
    assert FileState.seen(context, "a.txt") == :unseen

    # The same session can disappear between lookup and reply. A read
    # must no longer authorize a write, and a late record is a no-op.
    reading = LemieuxTest.Sync.exit_on_call(registry, key)
    assert FileState.seen(context, "a.txt") == :unseen
    assert {:seen, "/work/a.txt"} = Task.await(reading)

    writing = LemieuxTest.Sync.exit_on_call(registry, key)
    assert :ok = FileState.record(context, "a.txt", "f")
    assert {:record, "/work/a.txt", "f"} = Task.await(writing)
    assert FileState.seen(context, "a.txt") == :unseen
  end

  defp background_registry(context),
    do: Lemieux.Supervisor.background_registry(context.supervisor)
end
