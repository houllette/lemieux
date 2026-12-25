defmodule Lemieux.Environment.LocalTeardownTest do
  # A command the agent is running must not outlive the VM that started it,
  # however the VM ends: a closed terminal (SIGHUP to its process group),
  # `timeout` or a container stopping (SIGTERM), `kill -9`. Each case boots a
  # VM of its own, starts a command that backgrounds a child, ends the VM, and
  # looks for the child afterwards.
  use ExUnit.Case, async: true

  alias Lemieux.Environment.Local.ExCmd
  alias LemieuxTest.Shell

  @moduletag :tmp_dir

  unless match?({:unix, _}, :os.type()) and ExCmd.process_groups?() do
    @moduletag skip: "requires command process-group isolation and signalling"
  end

  # Signal the VM only once run/2 has armed its watchdog AND the shell
  # has started its child. The shell prints the child's PID on its own line,
  # and the port joins split reads before the test can act on a partial PID.
  @script ~S"""
  {:ok, _apps} = Application.ensure_all_started(:ex_cmd)

  {:ok, events} =
    Lemieux.Environment.Local.ExCmd.run("sleep 60 & echo $!; wait",
      cwd: System.fetch_env!("LMX_TEARDOWN_DIR"),
      timeout_ms: 60_000,
      max_output_bytes: 1_000_000
    )

  IO.write("ready #{System.pid()} ")
  Enum.each(events, fn {:data, bytes} -> IO.binwrite(bytes) end)
  """

  test "SIGTERM to the VM stops the command it was running", %{tmp_dir: dir} do
    {port, vm, child} = start_vm(dir)

    signal("TERM", vm)

    assert_vm_exited(port)
    assert :ok = Shell.wait_for_exit(child)
  end

  test "a closed terminal — SIGHUP to the VM's process group — stops it too", %{tmp_dir: dir} do
    {port, vm, child} = start_vm(dir)

    # The executable port starts a process group. Check that its leader
    # exec'd the VM before addressing that group by the VM's pid.
    assert {:os_pid, leader} = Port.info(port, :os_pid)
    assert Integer.to_string(leader) == vm
    signal("HUP", "-" <> vm)

    assert_vm_exited(port)
    assert :ok = Shell.wait_for_exit(child)
  end

  test "so does kill -9 of the VM", %{tmp_dir: dir} do
    {port, vm, child} = start_vm(dir)

    signal("KILL", vm)

    assert_vm_exited(port)
    assert :ok = Shell.wait_for_exit(child)
  end

  # The owner traps exits; an exit signal somebody sends it used to sit in
  # its mailbox, unread, while the command ran on.
  test "an exit signal sent to the command's owner tears the command down", %{tmp_dir: dir} do
    {owner, events} = run(dir, "sleep 60 & echo $! > child.pid; printf x; wait")
    consumer = consume(events)
    child = pid_file(dir, "child.pid")
    ref = Process.monitor(owner)

    # Queue shutdown, then stand the watchdog down before the owner can
    # signal the group. Otherwise the watchdog alone could kill the child
    # and hide a broken owner teardown. Releasing the lost port must also
    # preserve the owner's original exit reason.
    port = watchdog(owner)
    monitor = Port.monitor(port)
    :erlang.suspend_process(owner)

    try do
      Process.exit(owner, :shutdown)
      assert Port.command(port, "done\n")
      assert_receive {:DOWN, ^monitor, :port, ^port, :normal}
    after
      :erlang.resume_process(owner)
    end

    assert_receive {:DOWN, ^ref, :process, ^owner, :shutdown}
    assert :ok = Shell.wait_for_exit(child)
    Task.shutdown(consumer, :brutal_kill)
  end

  # What ExCmd's helper does to the shell when SIGINT or SIGTERM reaches the
  # VM's process group — Ctrl-C in a terminal — while the VM itself lives on.
  # The child keeps no hold on the output, so the command's end is seen at once.
  @tag :capture_log
  test "a shell killed by a signal does not leave what it was running", %{tmp_dir: dir} do
    {_owner, events} =
      run(
        dir,
        "echo $$ > shell.pid; sleep 60 > /dev/null 2>&1 & echo $! > child.pid; printf x; wait"
      )

    consumer = consume(events)
    shell = pid_file(dir, "shell.pid")
    child = pid_file(dir, "child.pid")

    signal("KILL", shell)

    assert [{:failed, :killed}] = Task.await(consumer, 10_000)
    assert :ok = Shell.wait_for_exit(child)
  end

  # Ended by itself, a command's background work is its own, as it always
  # was: the watchdog stands down instead of taking it.
  test "a command that finishes leaves what it started in the background", %{tmp_dir: dir} do
    {owner, events} = run(dir, "(sleep 60 > /dev/null 2>&1 & echo $! > child.pid)")
    # The owner keeps the watchdog port open until the stream reaches
    # EOF. The watchdog's exit is the last moment it could kill the child.
    {:os_pid, pid} = Port.info(watchdog(owner), :os_pid)
    assert Enum.to_list(events) == [{:exit_status, 0}]
    child = pid_file(dir, "child.pid")

    try do
      assert :ok = Shell.wait_for_exit(Integer.to_string(pid))
      assert Shell.running?(child)
    after
      signal("KILL", child)
    end

    assert :ok = Shell.wait_for_exit(child)
  end

  defp watchdog(owner) do
    {:links, links} = Process.info(owner, :links)
    [port] = Enum.filter(links, &is_port/1)
    port
  end

  # run/2 returns a stream monitored by its caller. Identify the owner
  # without scanning the VM for a process between two loop iterations.
  defp run(dir, command) do
    {:monitors, before} = Process.info(self(), :monitors)
    {:ok, events} = ExCmd.run(command, cwd: dir, timeout_ms: 60_000, max_output_bytes: 1_000_000)
    {:monitors, current} = Process.info(self(), :monitors)
    [process: owner] = current -- before
    {owner, events}
  end

  defp pid_file(dir, name), do: dir |> Path.join(name) |> File.read!() |> String.trim()

  defp consume(events) do
    test = self()

    consumer =
      Task.async(fn ->
        Enum.flat_map(events, fn
          {:data, "x"} ->
            send(test, {:started, self()})
            []

          event ->
            [event]
        end)
      end)

    pid = consumer.pid
    assert_receive {:started, ^pid}
    consumer
  end

  defp start_vm(dir) do
    elixir = System.find_executable("elixir")
    libraries = :lemieux |> :code.lib_dir() |> to_string() |> Path.dirname()

    port =
      Port.open({:spawn_executable, elixir}, [
        :binary,
        {:line, 1024},
        :exit_status,
        :stderr_to_stdout,
        args: ["--erl", "+S 2:2", "-e", @script],
        env: [
          {~c"ERL_LIBS", String.to_charlist(libraries)},
          {~c"LMX_TEARDOWN_DIR", String.to_charlist(dir)}
        ]
      ])

    assert_receive {^port, {:data, {:eol, "ready " <> ids}}}
    [vm, child] = String.split(ids)
    {port, vm, child}
  end

  defp assert_vm_exited(port) do
    assert_receive {^port, {:exit_status, _status}}
  end

  # The shell's own `kill`, so the test needs no procps either.
  defp signal(name, target),
    do: System.cmd("sh", ["-c", ~S(kill -s "$1" -- "$2" 2>/dev/null), "sh", name, target])
end
