defmodule Lmx.CLITest do
  # Restart receipt consumption changes the process environment.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lmx.CLI

  test "the release host dispatches provider-free learning controls through the library host" do
    caller = self()

    assert CLI.run(["learning", "inspect"],
             configure: fn -> :ok end,
             native_loader: fn -> :ok end,
             runner: fn argv ->
               send(caller, {:learning_command, argv})
               :ok
             end
           ) == 0

    assert_received {:learning_command, ["learning", "inspect"]}
    assert "learning" in Lemieux.CLI.commands()
  end

  @tag :tmp_dir
  test "the packaged host explains the bundled memory extension without a provider", %{
    tmp_dir: dir
  } do
    argv = [
      "explain",
      "--config",
      "none",
      "--agent-memory",
      "session",
      "--no-sandbox",
      "--model",
      "openai:gpt-6-sol"
    ]

    report =
      capture_io(fn ->
        assert CLI.run(argv,
                 configure: fn -> :ok end,
                 native_loader: fn -> :ok end,
                 runner: fn args -> Lemieux.CLI.run(args, cwd: dir, personal?: false) end
               ) == 0
      end)
      |> JSON.decode!()

    assert %{"mode" => "session", "recall_keys" => [], "access" => "read-write"} =
             report["diagnostics"]["agent_memory"]

    assert Enum.any?(report["tools"], &(&1["name"] == "agent_memory"))
  end

  if match?({:win32, _}, :os.type()) do
    @tag :tmp_dir
    test "native Windows reports the supported retention mode before starting a project run", %{
      tmp_dir: dir
    } do
      stderr =
        capture_io(:stderr, fn ->
          argv = [
            "explain",
            "--config",
            "none",
            "--model",
            "openai:gpt-6-sol",
            "--agent-memory",
            "project"
          ]

          assert CLI.run(argv,
                   configure: fn -> :ok end,
                   native_loader: fn -> :ok end,
                   runner: fn args ->
                     Lemieux.CLI.run(args, cwd: dir, state_dir: dir, personal?: false)
                   end
                 ) == 1
        end)

      assert stderr =~ "on native Windows use --agent-memory session"
    end
  end

  test "loads the native TUI before dispatching any command" do
    caller = self()

    status =
      CLI.run(["--version"],
        configure: fn ->
          send(caller, :configured)
          :ok
        end,
        native_loader: fn ->
          assert_received :configured
          send(caller, :native_loaded)
          :ok
        end,
        runner: fn argv ->
          assert_received :native_loaded
          send(caller, {:ran, argv})
          :ok
        end
      )

    assert status == 0
    assert_received {:ran, ["--version"]}
  end

  @tag :tmp_dir
  test "a restart receipt preserves launch flags but removes one-shot and old resume arguments",
       %{tmp_dir: dir} do
    argv = [
      "tui",
      "--config",
      "state dir",
      "--model",
      "openai:gpt-5.6",
      "--prompt",
      "do not repeat",
      "--resume=old",
      "--cwd",
      "/old project",
      "-c"
    ]

    path = Path.join(dir, "restart.json")
    assert :ok = CLI.prepare_restart(argv, %{id: "exact-session", cwd: "/work space"}, path)
    assert {:ok, bytes} = File.read(path)

    assert JSON.decode!(bytes) == [
             "--config",
             "state dir",
             "--resume",
             "exact-session",
             "-C",
             "/work space"
           ]

    assert {:ok, %File.Stat{type: :regular}} = File.stat(path)
  end

  # Erlang's Windows mode bits are not an ACL privacy check. Keep this
  # assertion on Unix while receipt contents and consumption run everywhere.
  @tag :unix
  @tag :tmp_dir
  test "a restart receipt is owner-only on Unix", %{tmp_dir: dir} do
    path = Path.join(dir, "restart.json")
    assert :ok = CLI.prepare_restart([], %{id: "exact-session", cwd: dir}, path)
    assert {:ok, %File.Stat{type: :regular, mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  @tag :tmp_dir
  test "restart flag values are not mistaken for command names or one-shot flags", %{tmp_dir: dir} do
    argv = [
      "--config",
      "tui",
      "--model=openai:gpt-5.6",
      "--prompt=hello",
      "--recall-key=export.format",
      "--recall-key",
      "release.notes",
      "--agent-memory",
      "project",
      "--system",
      "initial instructions",
      "--mcp-config",
      "old.json",
      "--no-mouse",
      "--sessions-dir",
      "my sessions"
    ]

    path = Path.join(dir, "restart.json")
    assert :ok = CLI.prepare_restart(argv, %{id: "changed-session", cwd: "/project"}, path)

    assert JSON.decode!(File.read!(path)) == [
             "--config",
             "tui",
             "--agent-memory",
             "project",
             "--no-mouse",
             "--sessions-dir",
             "my sessions",
             "--resume",
             "changed-session",
             "-C",
             "/project"
           ]
  end

  @tag :tmp_dir
  test "a restart receipt is consumed before dispatch and cannot replay twice", %{tmp_dir: dir} do
    path = Path.join(dir, "restart.json")
    previous = System.get_env("LMX_RESTART_FILE")
    System.put_env("LMX_RESTART_FILE", path)

    on_exit(fn ->
      if previous,
        do: System.put_env("LMX_RESTART_FILE", previous),
        else: System.delete_env("LMX_RESTART_FILE")
    end)

    args = ["--resume", "exact-session", "-C", "/work space"]
    File.write!(path, JSON.encode!(args))
    caller = self()

    opts = [
      configure: fn -> :ok end,
      native_loader: fn -> :ok end,
      runner: fn argv ->
        send(caller, {:dispatched, argv, File.read!(path)})
        :ok
      end
    ]

    assert CLI.run(["--prompt", "do not repeat"], opts) == 0
    assert_received {:dispatched, ^args, ""}
    refute_received {:dispatched, _, _}

    assert CLI.run(["--version"], opts) == 0
    assert_received {:dispatched, ["--version"], ""}
    refute_received {:dispatched, _, _}
  end

  test "preserves a command's non-zero status" do
    assert CLI.run(["run"],
             configure: fn -> :ok end,
             native_loader: fn -> :ok end,
             runner: fn _argv -> {:error, 7} end
           ) == 7
  end

  # The release runs this boundary through Lmx.Boot.main/0, the only process
  # entry, as `run(argv, &Lmx.CLI.run/1)`: a native library that cannot load
  # becomes a message and status 1, and nothing here halts the VM.
  test "a boundary crash becomes stderr and status 1 through the release's entry" do
    stderr =
      capture_io(:stderr, fn ->
        assert Lmx.Boot.run(
                 ["--version"],
                 &CLI.run(&1,
                   configure: fn -> :ok end,
                   native_loader: fn -> raise "wrong NIF" end
                 )
               ) == 1
      end)

    assert stderr =~ "lmx crashed: wrong NIF"
  end
end
