defmodule Lemieux.TUI.InitialPromptTest do
  # A host's `:prompt` — `lmx --prompt TEXT` — is the sitting's first
  # message: staged while the session starts, sent once it is up, and held
  # until the questions a sitting opens with are answered, so it reaches the
  # provider and the MCP servers the person chose rather than racing them.
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.TUI
  alias Lemieux.TUI.History

  # A screen whose session starts when the test says so, with `ready`
  # as the options the host's preparation answers with.
  defp starting(ready, opts) do
    # Releasing the held session measures prompt and trust sequencing. Load the
    # bundled model catalog before observing hydration on a cold test node.
    _ = LLMDB.models()

    {:ok, tasks} = Task.Supervisor.start_link()
    session = fake_session(snapshot("02FIRSTPROMPT"))

    start = fn _app ->
      receive do
        :go -> {:ok, session, ready}
      end
    end

    {:ok, app} =
      TUI.start_link(
        [test_mode: {80, 24}, name: nil, start_async: start, task_supervisor: tasks] ++ opts
      )

    loading = :sys.get_state(app).user_state
    %{app: app, task: loading.resume.initial_task.pid, session: session, loading: loading}
  end

  defp up(%{app: app, task: task, session: session}) do
    try do
      # Register the observer before releasing startup. Releasing first made
      # :sys.install race hydration/rendering on a loaded floor runner, so the
      # observer could time out before it had even begun watching the transition.
      :ok =
        LemieuxTest.Sync.state(app, &(&1.user_state.id == "02FIRSTPROMPT"), fn ->
          send(task, :go)
        end)
    rescue
      error in ExUnit.AssertionError ->
        # Preserve the failing wait while retaining the blocked startup phase
        # and stand-in requests; CI alone has observed this under Linux load.
        details =
          {Process.info(app, :current_stacktrace), Process.info(task, :current_stacktrace),
           Process.info(session, :messages)}

        reraise %{error | message: error.message <> "\nStartup diagnostics: #{inspect(details)}"},
                __STACKTRACE__
    end

    :sys.get_state(app).user_state
  end

  defp inject(app, keys), do: Enum.each(keys, &ExRatatui.Runtime.inject_event(app, key(&1)))

  # The first of the two the session reported, which is the one it was
  # asked for first: both come from the one stand-in process, in order.
  defp first_of(a, b) do
    assert_receive {kind, value} when kind in [a, b]
    {kind, value}
  end

  test "is staged while the session starts, and sent, echoed, once it is up" do
    screen = starting([], prompt: "fix the failing test", home: "/host/home")

    assert screen.loading.history.queued == ["fix the failing test"]
    refute_receive {:prompted, _text}, 100

    ready = up(screen)

    assert_receive {:prompted, "fix the failing test"}
    state = :sys.get_state(screen.app).user_state
    assert state.history.queued == []
    assert ready.id == "02FIRSTPROMPT"
    assert ready.references.home == "/host/home"
    assert screen(state) =~ "fix the failing test"
    assert "fix the failing test" in state.history.entries
  end

  # Typing ahead used to be dropped as the session came up: hydrating the
  # session rebuilt the history, queue and all.
  test "what was typed while it started goes after it, in order" do
    screen = starting([], prompt: "first")

    inject(screen.app, ~w(t h e n enter))
    assert :sys.get_state(screen.app).user_state.history.queued == ["first", "then"]

    up(screen)
    assert_receive {:prompted, "first"}
    refute_receive {:prompted, "then"}, 100

    send(screen.app, {:lemieux, "02FIRSTPROMPT", {:finished, :stop}})
    assert_receive {:prompted, "then"}
  end

  test "a keystroke or paste reveals the draft and pending steps before startup finishes" do
    frame = %ExRatatui.Frame{width: 80, height: 24}
    log = String.duplicate("line\n", 220)

    for {event, displayed, source} <- [
          {key("x"), "x", "x"},
          {%ExRatatui.Event.Paste{content: log}, "[1,100 Characters]", log}
        ] do
      start = starting([], [])
      assert start.loading.overlay
      ExRatatui.Runtime.inject_event(start.app, event)
      typing = :sys.get_state(start.app).user_state
      assert typing.resume.startup_status == :loading
      assert typing.overlay == nil
      painted = screen_at(typing, frame)
      assert painted =~ "Preparing session"
      assert painted =~ displayed
      assert typed(typing) == displayed

      ready = up(start)
      assert TUI.Pastes.text(ready) == source
      assert ready.history.queued == []
      refute_received {:prompted, _}
      GenServer.stop(start.app)
    end
  end

  test "typing ahead during team startup edits the goal without queuing a solo turn" do
    setup = %{start: fn _, _ -> flunk("unexpected launch") end, member: "auto"}
    request = {"swarm", "Trace retries"}

    ready = [
      team_request: request,
      team_setup: setup,
      commands: [Lemieux.Conversation.Command.Team]
    ]

    start = starting(ready, team_request: request)
    pasted = String.duplicate(" with evidence", 90)
    ExRatatui.Runtime.inject_event(start.app, %ExRatatui.Event.Paste{content: pasted})
    inject(start.app, ["enter"])
    typing = :sys.get_state(start.app).user_state
    assert typing.history.queued == []
    assert TUI.Pastes.text(typing) == "Trace retries" <> pasted

    wizard = up(start)
    assert wizard.modal.kind == :team_setup
    assert ExRatatui.textarea_get_value(wizard.modal.inputs.goal) == "Trace retries" <> pasted
    assert wizard.history.queued == []
    refute_received {:prompted, _}
    GenServer.stop(start.app)
  end

  test "a history lookup during discovery defers team setup until the editor is available" do
    setup = %{start: fn _, _ -> flunk("unexpected launch") end, member: "auto"}
    request = {"orchestrated", "Trace retries"}

    ready = [
      team_request: request,
      team_setup: setup,
      commands: [Lemieux.Conversation.Command.Team]
    ]

    start = starting(ready, team_request: request)
    ExRatatui.Runtime.inject_event(start.app, key("r", ["ctrl"]))
    assert :sys.get_state(start.app).user_state.modal.kind == :history_search
    assert up(start).modal.kind == :history_search

    :ok =
      LemieuxTest.Sync.state(
        start.app,
        &match?(%{user_state: %{modal: %{kind: :team_setup}}}, &1),
        fn ->
          inject(start.app, ["esc"])
        end
      )

    wizard = :sys.get_state(start.app).user_state
    assert ExRatatui.textarea_get_value(wizard.modal.inputs.goal) == "Trace retries"
    refute_received {:prompted, _}
    GenServer.stop(start.app)
  end

  test "waits for the provider setup, and goes to the model chosen there" do
    local = %{id: "local", label: "Local", model: "ollama:small", key?: false}
    screen = starting([first_run: %{providers: [local], config_path: nil}], prompt: "hello")

    state = up(screen)
    assert %{kind: :first_run} = state.modal
    refute_receive {:prompted, _text}, 100

    inject(screen.app, ~w(down enter))

    assert {:set_model, "ollama:small"} = first_of(:set_model, :prompted)
    assert_receive {:prompted, "hello"}
  end

  test "goes once the provider setup is skipped" do
    local = %{id: "local", label: "Local", model: "ollama:small", key?: false}
    screen = starting([first_run: %{providers: [local], config_path: nil}], prompt: "hello")

    up(screen)
    refute_receive {:prompted, _text}, 100

    inject(screen.app, ["esc"])
    assert_receive {:prompted, "hello"}
  end

  describe "a repository's MCP servers" do
    @describetag :tmp_dir

    defp repository(dir) do
      repo = LemieuxTest.Paths.git_root!(dir, "repo")

      File.write!(
        Path.join(repo, ".mcp.json"),
        ~s({"mcpServers":{"docs":{"command":"docs-server"}}})
      )

      %{store: Path.join(dir, "trust"), cwd: repo}
    end

    defp starting_with_status(ready, prompt) do
      owner = self()

      starting(ready,
        prompt: prompt,
        program_status: fn status, metadata -> send(owner, {:status, status, metadata}) end
      )
    end

    test "trusted, they start before it is sent", %{tmp_dir: dir} do
      screen = starting_with_status([mcp_trust: repository(dir)], "use the docs")

      up(screen)
      assert_receive {:status, {:blocked, :permission}, []}
      assert :sys.get_state(screen.app).user_state.modal.kind == :trust
      refute_receive {:prompted, _text}, 100

      send(screen.app, :unrelated)
      :sys.get_state(screen.app)
      refute_received {:status, {:blocked, :permission}, _}
      inject(screen.app, ["1"])

      assert {:added_mcp, [%{"name" => "docs"}]} = first_of(:added_mcp, :prompted)
      assert_receive {:prompted, "use the docs"}
      assert :sys.get_state(screen.app).user_state.terminal.last_program_status == :working
    end

    test "put off with Not now, it is sent at once", %{tmp_dir: dir} do
      screen = starting_with_status([mcp_trust: repository(dir)], "use the docs")

      up(screen)
      assert_receive {:status, {:blocked, :permission}, []}
      assert :sys.get_state(screen.app).user_state.modal.kind == :trust
      refute_receive {:prompted, _text}, 100

      inject(screen.app, ["3"])
      assert_receive {:prompted, "use the docs"}
      assert :sys.get_state(screen.app).user_state.terminal.last_program_status == :working
      refute_received {:added_mcp, _servers}
    end

    test "declining an idle session's trust panel restores idle", %{tmp_dir: dir} do
      screen = starting_with_status([mcp_trust: repository(dir)], nil)
      up(screen)
      assert_receive {:status, {:blocked, :permission}, []}
      inject(screen.app, ["2"])
      assert_receive {:status, :idle, []}
      assert :sys.get_state(screen.app).user_state.modal == nil
    end

    test "with nothing to ask about, it waits only for the check", %{tmp_dir: dir} do
      empty = LemieuxTest.Paths.git_root!(dir, "empty")
      screen = starting_with_status([mcp_trust: %{store: dir, cwd: empty}], "hello")

      up(screen)
      assert_receive {:prompted, "hello"}
      assert :sys.get_state(screen.app).user_state.terminal.last_program_status == :working
      refute_received {:status, {:blocked, :permission}, _}
    end
  end

  test "a screen whose host started the session first sends it once mounted" do
    session = fake_session(snapshot("02STARTEDFIRST"))

    {:ok, _app} =
      TUI.start_link(
        test_mode: {80, 24},
        name: nil,
        start: fn -> {:ok, session} end,
        prompt: "from the host"
      )

    assert_receive {:prompted, "from the host"}
  end

  test "answering a question nothing was held for sends nothing" do
    state = %{tui() | history: History.staged(tui().history, "staged")}

    assert History.answered(state, :trust) == state
    refute_received :continue_queued

    held = History.hold(state, :trust)
    assert History.held?(held.history)
    refute History.held?(History.answered(held, :trust).history)
    assert_received :continue_queued
  end
end
