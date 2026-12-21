defmodule Lemieux.CLI.ProgramResumeTest do
  use ExUnit.Case, async: false

  alias Lemieux.CLI.Options
  alias Lemieux.CLI.ProgramResume

  @token "dummy-token-replace-me"
  @pid "74877"
  @time 1_795_543_200

  defp sequence(argv, cwd), do: ProgramResume.sequence(argv, cwd, @pid, @time, @token)

  test "encodes the published resume, cwd and clear vectors byte for byte" do
    assert sequence(["nvim", "-S", "/home/user/.local/state/nvim/sessions/8f2c1d.vim"], nil) ==
             "\e]7577;pid=74877:time=1795543200:argv=bnZpbQ==,LVM=," <>
               "L2hvbWUvdXNlci8ubG9jYWwvc3RhdGUvbnZpbS9zZXNzaW9ucy84ZjJjMWQudmlt:" <>
               "mac=9dbb99bfb856749a87563839d7ce9062818d78cf25909db93f309e0cd3b1909b\e\\"

    assert sequence(["lazygit"], "/home/user/src/project") ==
             "\e]7577;pid=74877:time=1795543200:argv=bGF6eWdpdA==:cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA==:" <>
               "mac=35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1\e\\"

    assert sequence(:clear, nil) ==
             "\e]7577;pid=74877:time=1795543200:clear=1:" <>
               "mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\e\\"
  end

  test "unrepresentable replacements explicitly clear the previous record" do
    for {argv, cwd} <- [
          {["lmx", "bad\nargument"], "/tmp"},
          {["lmx", <<255>>], "/tmp"},
          {["lmx"], "/tmp/\u009d"},
          {["lmx"], "relative"},
          {["./script"], "/tmp"},
          {["lmx", String.duplicate("x", 2048)], "/tmp"},
          {List.duplicate("x", 65), "/tmp"}
        ] do
      assert sequence(argv, cwd) == sequence(:clear, nil)
    end
  end

  test "claims only valid tokens and removes even invalid ones from child environments" do
    original = System.get_env("OSC7577_TOKEN")

    on_exit(fn ->
      if original,
        do: System.put_env("OSC7577_TOKEN", original),
        else: System.delete_env("OSC7577_TOKEN")
    end)

    for value <- [nil, "short", String.duplicate("a", 65), @token <> "\n"] do
      if value,
        do: System.put_env("OSC7577_TOKEN", value),
        else: System.delete_env("OSC7577_TOKEN")

      assert ProgramResume.claim({:release, "/bin/lmx"}, @pid) == []
      refute System.get_env("OSC7577_TOKEN")
    end

    System.put_env("OSC7577_TOKEN", @token)
    opts = ProgramResume.claim({:release, "/bin/lmx"}, @pid)
    assert is_function(opts[:resume_reporter], 1) == match?({:unix, _}, :os.type())
    refute System.get_env("OSC7577_TOKEN")

    assert {"", 0} =
             System.cmd("python3", [
               "-c",
               "import os, sys; sys.exit(int('OSC7577_TOKEN' in os.environ))"
             ])
  end

  test "preserves explicit restrictions and clears when the original launch cannot be represented" do
    argv = ~w(--config none --no-project-mcp --permission-mode plan --max-requests 2 --sandbox)
    argv = argv ++ ~w(--agent-memory project --recall-key export.format --no-memory-search)
    {:ok, options} = Options.parse(argv, command: :tui)
    encode = fn command, dir -> {command, dir} end
    report = ProgramResume.reporter({:release, "/bin/lmx"}, options, encode)
    assert {command, "/tmp"} = report.({"SESSION", "/tmp"})
    assert "--no-project-mcp" in command
    assert "--sandbox" in command
    assert "--no-memory-search" in command
    assert ["--agent-memory", "project"] in Enum.chunk_every(command, 2, 1)
    refute "export.format" in command
    assert ["--permission-mode", "plan"] in Enum.chunk_every(command, 2, 1)
    assert ["--max-requests", "2"] in Enum.chunk_every(command, 2, 1)

    {:ok, custom} = Options.parse(argv ++ ["--hooks", "local-hooks.json"], command: :tui)
    report = ProgramResume.reporter({:release, "/bin/lmx"}, custom, encode)
    assert report.({"SESSION", "/tmp"}) == {:clear, nil}
  end

  test "automatic restore preserves memory ceilings and cannot silently drop a requirement" do
    argv =
      ~w(--config none --agent-memory project --memory-access read-only --memory-max-bytes 300 --memory-timeout-ms 75)

    encode = fn command, dir -> {command, dir} end
    {:ok, options} = Options.parse(argv, command: :tui)
    report = ProgramResume.reporter({:release, "/bin/lmx"}, options, encode)
    assert {command, "/tmp"} = report.({"SESSION", "/tmp"})
    pairs = Enum.chunk_every(command, 2, 1)
    assert ["--memory-access", "read-only"] in pairs
    assert ["--memory-max-bytes", "300"] in pairs
    assert ["--memory-timeout-ms", "75"] in pairs
    {:ok, strict} = Options.parse(argv ++ ["--require-recall-key", "private.key"], command: :tui)
    report = ProgramResume.reporter({:release, "/bin/lmx"}, strict, encode)
    assert report.({"SESSION", "/tmp"}) == {:clear, nil}
  end

  @tag :tmp_dir
  test "reports the resolved store and config without replaying the starting prompt", %{
    tmp_dir: dir
  } do
    folder = Path.join(dir, "custom sessions")

    {:ok, options} =
      Options.parse(["--config", "none", "--sessions-dir", folder, "--prompt", "private"],
        command: :tui
      )

    write = fn argv, cwd -> {argv, cwd} end
    installed = ProgramResume.reporter({:release, "/opt/lmx"}, options, write)
    workspace = Path.join(dir, "workspace")

    assert installed.({"Second", workspace}) ==
             {["/opt/lmx", "--resume", "Second", "--config", "none", "--sessions-dir", folder],
              workspace}

    checkout = Path.join(dir, "source")
    source = ProgramResume.reporter({:mix, checkout}, options, write)

    assert source.({"Second", workspace}) ==
             {[
                "mix",
                "lmx",
                "-C",
                workspace,
                "--resume",
                "Second",
                "--config",
                "none",
                "--sessions-dir",
                folder
              ], checkout}

    assert installed.({"Second", nil}) == {:clear, nil}
  end
end
