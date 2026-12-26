defmodule Lemieux.CLI.TUISigtermPtyTest do
  # A real VM on a pseudo-terminal: `mix lmx`, the source terminal UI, sent
  # SIGTERM once its screen is up (test/fixtures/tui_sigterm.py). Its trap
  # (`Lemieux.CLI.TUI`) used to stop the screen with `:shutdown`, an exit
  # signal that took the command linked to the screen with it: Elixir's
  # script runner printed `** (EXIT from #PID<…>) shutdown` under the
  # restored screen and the VM exited 1.
  #
  # The child is hermetic as far as it can be: `--config none`, a home
  # directory of its own (its transcript and crash directory go there), no
  # provider keys (the suite removed them from this VM's environment, which
  # it inherits). An explicit local model starts at an empty prompt. No
  # prompt is submitted. Waiting for onboarding left a ready terminal
  # running for three minutes whenever it skipped the provider picker.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @fixture Path.expand("../../fixtures/tui_sigterm.py", __DIR__)
  # The cursor styles the first letter of the hint separately.
  @marker "say what to change"

  if match?({:win32, _}, :os.type()),
    do: @moduletag(skip: "pseudo-terminals are a Unix facility")

  # Return the fixture's report and every byte the terminal received.
  defp on_a_terminal(dir, command, env \\ [], marker \\ @marker) do
    {json, 0} =
      System.cmd("python3", [@fixture, "180", marker | command],
        env: hermetic(dir) ++ env,
        cd: File.cwd!()
      )

    result = JSON.decode!(json)
    {result, Base.decode64!(result["output"])}
  end

  # Mix keeps its archives, Hex among them, outside the home directory this
  # moves, wherever this VM found them: `Mix.Utils.mix_home/0` follows
  # `MIX_HOME`, then `MIX_XDG`, then `~/.mix`, and with only `HOME` moved, a
  # Mix home that follows XDG was looked for under the new one. Hex's own
  # home is left to follow the new one: loading a compiled, locked project
  # needs nothing from its cache, nor from its configuration, which holds
  # the contributor's hex.pm credentials.
  defp hermetic(dir) do
    [
      {"HOME", dir},
      {"MIX_HOME", Mix.Utils.mix_home()},
      {"HEX_HOME", nil},
      # The build this suite runs from, rather than a dev build to compile.
      {"MIX_ENV", "test"},
      # A child Mix VM starts ReqLLM before it loads any test helper. HOME
      # does not isolate the checkout's .env from that application.
      {"ERL_AFLAGS",
       String.trim(System.get_env("ERL_AFLAGS", "") <> " -req_llm load_dotenv false")},
      {"LMX_CONFIG", "none"},
      {"LMX_MODEL", "ollama:lmx-pty"},
      {"LMX_PROJECT_MCP", "0"},
      {"TERM", "xterm-256color"}
    ]
  end

  defp tail(output),
    do:
      inspect(binary_part(output, max(byte_size(output) - 1200, 0), min(byte_size(output), 1200)))

  defp mix, do: System.find_executable("mix") || flunk("mix is not on PATH")

  @keyboard_probe ~S"""
  alias Lemieux.TUI
  alias ExRatatui.Runtime

  false = Application.fetch_env!(:req_llm, :load_dotenv)
  {:ok, screen} = TUI.start_link(name: nil, background: :dark, models: ["test:model"])
  flush = fn text -> IO.write("\r\n#{text}\r\n") end
  flush.("KEYBOARD_PROBE_READY")

  if Runtime.snapshot(screen).keyboard_enhancement do
    Enum.reduce_while(1..250, nil, fn _, _ ->
      %{user_state: ui} = :sys.get_state(screen)
      draft = ExRatatui.textarea_get_value(ui.input)

      if String.ends_with?(draft, "second") do
        result = {draft, ExRatatui.textarea_cursor(ui.input), ui.history.entries}
        GenServer.stop(screen)
        flush.("KEYBOARD_PROBE_DONE #{inspect(result)}")
        {:halt, :ok}
      else
        Process.sleep(20)
        {:cont, nil}
      end
    end)
  end
  """

  @tag timeout: 240_000
  test "the local terminal negotiates and restores modified Enter support", %{tmp_dir: dir} do
    {result, output} =
      on_a_terminal(
        dir,
        ["--keys", mix(), "run", "-e", @keyboard_probe],
        [],
        "KEYBOARD_PROBE_READY"
      )

    assert result["opened"], tail(output)
    assert output =~ "\e[>15u"
    assert output =~ ~S(KEYBOARD_PROBE_DONE {"first\nsecond", {1, 6}, []})
    assert output =~ "\e[<1u"
    assert result["status"] == 0
  end

  @tag timeout: 240_000
  test "SIGTERM to a running source terminal UI restores the screen and exits at once",
       %{tmp_dir: dir} do
    {result, output} = on_a_terminal(dir, [mix(), "lmx"])

    assert result["opened"], "the terminal UI never drew its prompt: #{tail(output)}"

    assert is_number(result["seconds"]),
           "the VM did not exit within 20 s of SIGTERM: #{tail(output)}"

    assert result["seconds"] < 10, "the VM took #{result["seconds"]} s to exit: #{tail(output)}"

    after_signal =
      binary_part(output, result["stopped_at"], byte_size(output) - result["stopped_at"])

    assert after_signal =~ "\e[?1049l", "the screen was not restored: #{tail(output)}"
    refute output =~ "** (EXIT", "the command died with the screen: #{tail(output)}"
    assert result["status"] == 0, "mix lmx exited #{result["status"]}: #{tail(output)}"
  end

  # `LMX_LOG_LEVEL` prints log lines on standard error, which is this
  # terminal, and they drew over the frame. Prove that the logger reaches
  # the terminal before startup, then make one more attempt after the PTY
  # has seen the prompt. A quiet screen alone cannot prove the probe ran.
  @probe ~S"""
  require Logger
  log = fn ->
    Logger.error("lmx-log-probe")
    Logger.flush()
  end
  log.()
  spawn(fn ->
    path = Path.join(System.fetch_env!("HOME"), "log-request")
    Stream.repeatedly(fn -> Process.sleep(10) end) |> Enum.find(fn _ -> File.exists?(path) end)
    log.()
    File.rm!(path)
  end)
  Mix.Task.run("lmx", [])
  """

  @tag timeout: 240_000
  test "with LMX_LOG_LEVEL set, no log line is drawn over the screen", %{tmp_dir: dir} do
    {result, output} =
      on_a_terminal(dir, ["--log", mix(), "run", "-e", @probe], [{"LMX_LOG_LEVEL", "debug"}])

    assert result["opened"], "the terminal UI never drew its prompt: #{tail(output)}"
    assert result["logged"], "the log probe did not complete while the screen was open"
    {drawn, _length} = :binary.match(output, @marker)

    {left, _length} =
      :binary.match(output, "\e[?1049l", scope: {drawn, byte_size(output) - drawn}) ||
        flunk("the screen was not left: #{tail(output)}")

    screen = binary_part(output, drawn, left - drawn)

    assert binary_part(output, 0, drawn) =~ "[error] lmx-log-probe",
           "the probe never reached the terminal: #{tail(output)}"

    refute screen =~ "lmx-log-probe", "a log line was drawn over the screen: #{inspect(screen)}"
    refute screen =~ ~r/\[(debug|info|notice|warning|error)\]/, inspect(screen)
  end
end
