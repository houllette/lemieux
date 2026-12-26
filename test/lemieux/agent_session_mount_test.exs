defmodule Lemieux.AgentSessionMountTest do
  use ExUnit.Case, async: true

  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.Memory

  @moduletag :tmp_dir

  # Registration precedes init. Hold the name until the worker asks for
  # readiness, then end the startup without ever publishing a session tree.
  test "a runtime that exits during startup returns a supervisor error", %{tmp_dir: root} do
    supervisor = Module.concat(__MODULE__, Starting)
    owner = self()

    startup =
      Task.async(fn ->
        Process.register(self(), supervisor)
        send(owner, :registered)
        assert_receive {:"$gen_call", _, :count_children}
        :ok
      end)

    assert_receive :registered
    assert {:error, {:supervisor, {:normal, _}}} = run(root, supervisor, "unreachable")
    assert :ok = Task.await(startup)
  end

  # Two benchmark workers once raced to mount the convenience runtime: the
  # loser saw the supervisor's name registered before its children existed
  # and failed its attempt with `:noproc` in zero seconds. Eight workers on a
  # fresh runtime name must all complete.
  test "concurrent workers mounting the same fresh runtime all complete", %{tmp_dir: root} do
    supervisor = :"Lemieux.MountRace#{System.unique_integer([:positive])}"

    on_exit(fn ->
      if pid = Process.whereis(supervisor), do: Supervisor.stop(pid)
    end)

    runtimes =
      1..8
      |> Task.async_stream(
        fn index ->
          cwd = Path.join(root, "w#{index}")
          File.mkdir_p!(cwd)

          answer = "done #{index}"

          assert {:ok, %{"status" => "completed", "answer" => ^answer}} =
                   run(cwd, supervisor, answer)

          Process.whereis(supervisor)
        end,
        max_concurrency: 8,
        timeout: 20_000
      )
      |> Enum.map(fn {:ok, pid} -> pid end)

    assert [runtime] = Enum.uniq(runtimes)
    assert is_pid(runtime) and runtime == Process.whereis(supervisor)
    assert Lemieux.sessions(supervisor) == []
  end

  defp run(cwd, supervisor, answer) do
    {:ok, store} = Memory.new()

    Lemieux.Agent.run(
      Lemieux.Agent.Session,
      %{prompt: "Say done.", cwd: cwd, timeout_ms: 10_000},
      provider: Scripted.new([Scripted.complete(answer)]),
      model: "test:model",
      store: store,
      sessions_dir: Path.join(cwd, "sessions"),
      supervisor: supervisor,
      detach_runtime: true
    )
  end
end
