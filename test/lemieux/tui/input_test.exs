defmodule Lemieux.TUI.InputTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.Key
  alias ExRatatui.Event.Paste
  alias ExRatatui.Frame
  alias ExRatatui.Widgets.Paragraph
  alias ExRatatui.Widgets.Tabs
  alias Lemieux.Entry
  alias Lemieux.Extensions.Workspace.Skill
  alias Lemieux.MCP.Config, as: MCPConfig
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias Lemieux.TUI
  alias LemieuxTest.SessionFixtures

  @frame %Frame{width: 80, height: 24}

  describe "typing" do
    test "Shift+Enter starts an empty draft and preserves a working draft with choices open" do
      empty = tui() |> press("enter", ["shift"])
      assert typed(empty) == "\n"
      assert caret(empty) == {1, 0}

      busy = tui(theme: "dark") |> type("/theme l")
      assert suggestions(busy).items == ["light"]
      busy = put_in(busy.conversation.busy?, true)
      continued = busy |> press("enter", ["shift"]) |> type("next") |> press("enter", ["shift"])

      assert typed(continued) == "/theme l\nnext\n"
      assert caret(continued) == {2, 0}
      assert continued.history.entries == []
      assert continued.history.queued == []
    end

    test "Shift+Enter inserts one newline at the caret and its release never submits" do
      state = tui() |> type("first second") |> press("left") |> press("left")
      assert caret(state) == {0, 10}

      after_press = press(state, "enter", ["shift"])
      assert typed(after_press) == "first seco\nnd"
      assert caret(after_press) == {1, 0}
      assert after_press.lines == state.lines
      assert after_press.history.entries == []

      assert {:noreply, after_release} =
               TUI.handle_event(
                 %Key{code: "enter", kind: "release", modifiers: []},
                 after_press
               )

      assert typed(after_release) == "first seco\nnd"
      assert after_release.history.entries == []
    end

    test "Shift+Enter keeps the existing draft visible when the composer grows" do
      state = tui() |> type("keep this draft")
      terminal = ExRatatui.init_test_terminal(@frame.width, @frame.height)

      assert :ok = ExRatatui.draw(terminal, TUI.render(state, @frame))
      assert ExRatatui.get_buffer_content(terminal) =~ "keep this draft"

      continued = press(state, "enter", ["shift"])
      assert :ok = ExRatatui.draw(terminal, TUI.render(continued, @frame))

      screen = ExRatatui.get_buffer_content(terminal)
      assert screen =~ "keep this draft"
      assert typed(continued) == "keep this draft\n"
      assert caret(continued) == {1, 0}
      assert continued.history.entries == []
    end

    test "a printable key lands in the input box" do
      assert tui() |> type("hello") |> typed() == "hello"
    end

    test "and shows up on screen, because a terminal is not echoing it here" do
      assert tui() |> type("hello") |> screen() =~ "hello"
    end

    test "a space is a printable key like any other" do
      assert tui() |> type("say hi") |> typed() == "say hi"
    end

    test "backspace takes one back" do
      assert tui() |> type("hello") |> press("backspace") |> typed() == "hell"
    end

    test "backspace on an empty line is not an error" do
      assert tui() |> press("backspace") |> typed() == ""
    end

    test "a key that is not a character is ignored rather than inserted" do
      assert tui() |> type("hi") |> press("f12") |> typed() == "hi"
    end

    # The editing itself is the widget's; what these check is that the keys
    # reach it at all, which is the half that silently does nothing when a
    # binding is missing.
    test "the cursor moves, and typing lands where it is" do
      state = tui() |> type("helo") |> press("left")

      assert caret(state) == {0, 3}
      assert state |> type("l") |> typed() == "hello"
    end

    test "home and end reach the ends" do
      state = tui() |> type("world") |> press("home") |> type("hello ")

      assert typed(state) == "hello world"
      assert state |> press("end") |> type("!") |> typed() == "hello world!"
    end

    test "ctrl-w takes back a word" do
      assert tui() |> type("say hello") |> press("w", ["ctrl"]) |> typed() == "say "
    end

    # Cmd-Backspace arrives as Ctrl-U from most macOS terminals (#23).
    test "ctrl-u deletes back to the start of the line" do
      state = tui() |> type("say hello") |> press("left") |> press("left")

      assert state |> press("u", ["ctrl"]) |> typed() == "lo"
    end

    test "ctrl-u held down never brings deleted text back" do
      state =
        tui()
        |> type("hello")
        |> press("backspace")
        |> press("backspace")
        |> press("u", ["ctrl"])
        |> press("u", ["ctrl"])

      assert typed(state) == ""
    end

    test "ctrl-u at the start of a line joins it to the line above" do
      state = tui() |> type("one") |> press("enter", ["shift"]) |> type("two") |> press("home")

      assert state |> press("u", ["ctrl"]) |> typed() == "onetwo"
    end

    test "cmd-backspace reported as itself deletes back to the start of the line" do
      assert tui() |> type("say hello") |> press("backspace", ["super"]) |> typed() == ""
    end

    test "a character with Command, Hyper or Meta held types nothing" do
      for modifier <- ["super", "hyper", "meta"] do
        assert tui() |> press("k", [modifier]) |> typed() == ""
      end

      assert tui() |> press("K", ["shift"]) |> typed() == "K"
    end

    test "a control character is never typed into the box" do
      for code <- ["\e", "\a", "\u0085"] do
        assert tui() |> type("hi") |> press(code) |> typed() == "hi"
      end
    end

    test "ctrl-z undoes, so the editor's undo still has a key" do
      state = tui() |> type("say hello") |> press("u", ["ctrl"])

      assert state |> press("z", ["ctrl"]) |> typed() == "say hello"
    end

    test "alt-b moves back a word without deleting it" do
      assert tui() |> type("say hello") |> press("b", ["alt"]) |> type("X") |> typed() ==
               "say Xhello"
    end

    # The reason for handing the box to the library rather than hand-rolling
    # it: selection is the part not worth writing twice.
    test "shift and an arrow select, and typing replaces the selection" do
      state =
        tui()
        |> type("hello")
        |> press("home")
        |> press("right", ["shift"])
        |> press("right", ["shift"])
        |> type("X")

      assert typed(state) == "Xllo"
    end

    test "enter inside a paste makes a line rather than sending" do
      state = tui()

      assert {:noreply, state} =
               TUI.handle_event(%ExRatatui.Event.Paste{content: "one\ntwo"}, state)

      assert typed(state) == "one\ntwo"
    end

    test "ctrl-c requires a quick second press to leave" do
      assert {:noreply, armed} = TUI.handle_event(key("c", ["ctrl"]), tui())
      assert screen(armed) =~ "ctrl-c again to leave"
      assert {:stop, _state} = TUI.handle_event(key("c", ["ctrl"]), armed)
    end

    test "ctrl-c after the 750ms window arms a new exit instead" do
      expired = %{tui() | exit_armed: {make_ref(), System.monotonic_time(:millisecond) - 1}}

      assert {:noreply, rearmed} = TUI.handle_event(key("c", ["ctrl"]), expired)
      assert {token, deadline} = rearmed.exit_armed
      assert is_reference(token) and token != elem(expired.exit_armed, 0)
      assert deadline > elem(expired.exit_armed, 1)
      assert screen(rearmed) =~ "ctrl-c again to leave"
    end

    test "the ctrl-c exit prompt expires and is not otherwise displayed" do
      refute screen(tui()) =~ "ctrl-c"

      assert {:noreply, %{exit_armed: {token, _expires_at}} = armed} =
               TUI.handle_event(key("c", ["ctrl"]), tui())

      assert {:noreply, disarmed} = TUI.handle_info({:ctrl_c_expired, token}, armed)
      assert disarmed.exit_armed == nil
      refute screen(disarmed) =~ "ctrl-c"
    end

    # Ctrl-C is the exit chord. Plain "c" is a letter somebody is typing, and
    # a TUI that quit on it would be unusable.
    test "and a plain c is just a letter" do
      assert {:noreply, state} = TUI.handle_event(key("c"), tui())
      assert typed(state) == "c"
    end
  end

  describe "the habs easter egg" do
    # Hidden means hidden: a command that shows up in `/help` or in the
    # completion menu is a feature, and this one is a joke.
    test "/habs is absent from help and from the completion menu" do
      refute Lemieux.Conversation.help() =~ "/habs"
      refute Enum.any?(suggestions(tui() |> type("/")).items, &(&1 =~ "habs"))
      assert tui() |> type("/hab") |> suggestions() == nil
    end

    test "/habs animates over the screen and hands it back untouched" do
      state = tui(lines: [{:model, "an answer worth keeping"}]) |> type("/habs")

      assert screen(state) =~ "an answer worth keeping"

      state = press(state, "enter")

      assert %{frame: 0, tick: tick} = state.overlay
      assert state.overlay.text == "GO HABS GO"
      assert banner(state) =~ "█"
      refute screen(state) =~ "an answer worth keeping"

      state = run_overlay(state, tick)

      assert screen(state) =~ "an answer worth keeping"
    end

    # The banner covers the input box and any panel; a key typed under it
    # would be answered on a screen the person cannot see (issue #4).
    test "a key ends the banner at once and is then answered on the visible screen" do
      state = tui(lines: [{:model, "an answer worth keeping"}]) |> type("/habs") |> press("enter")
      assert %{frame: 0} = state.overlay

      state = type(state, "x")

      assert is_nil(state.overlay)
      assert typed(state) == "x"
      assert screen(state) =~ "an answer worth keeping"
    end

    # Every frame the animation asks for, until it stops asking.
    defp run_overlay(state, tick, steps \\ 40)

    defp run_overlay(%{overlay: nil} = state, _tick, _steps), do: state

    defp run_overlay(state, tick, steps) when steps > 0 do
      assert {:noreply, state} = TUI.handle_info({:habs_tick, tick}, state)

      run_overlay(state, tick, steps - 1)
    end

    defp banner(state) do
      state
      |> TUI.render(@frame)
      |> Enum.find_value("", fn
        {%Paragraph{text: lines}, _rect} when is_list(lines) ->
          Enum.map_join(lines, &Enum.map_join(&1.spans, fn span -> span.content end))

        _other ->
          nil
      end)
    end
  end

  describe "drafts while the agent is working" do
    test "ctrl-c cancels a busy conversation instead of leaving" do
      state = working()
      state = put_in(state.conversation.asking, "question-call")
      cancelled = press(state, "c", ["ctrl"])
      assert_receive :cancelled
      assert cancelled.conversation.busy?
      assert cancelled.conversation.asking == nil
      assert cancelled.exit_armed == nil
    end

    test "shows steer and queue choices as soon as a draft is typed" do
      state = working() |> type("one more thing")
      assert status_row(state) =~ "Enter steer · Tab queue"

      queued = press(state, "tab")
      assert typed(queued) == ""
      assert queued.history.queued == ["one more thing"]
      assert status_row(queued) =~ "queued for next turn"
      assert status_row(queued) =~ "Alt+1–9 select, Alt+E revise / Alt+U unstage"
      assert screen(queued) =~ "1. one more thing"
    end

    test "a busy command palette keeps the queue count without advertising a steer" do
      state = working() |> type("after this") |> press("tab") |> type("/")
      assert status_row(state) =~ "1 queued for next turn"
      refute status_row(state) =~ "Enter steer"
      refute status_row(state) =~ "Tab queue"

      message = state |> press("esc") |> type("continue")
      assert status_row(message) =~ "Enter steer · Tab queue (1/9)"
    end

    test "a slash command can be queued and runs only after the active turn" do
      queued = working() |> type("/compact") |> press("tab") |> press("tab")

      assert queued.history.queued == ["/compact"]
      assert typed(queued) == ""
      refute_receive :compacting, 20

      finished = info(queued, {:finished, :stop})
      assert_receive :compacting
      assert_receive {:compaction_result, result}
      assert {:noreply, _settled} = TUI.handle_info({:compaction_result, result}, finished)
      assert finished.history.queued == []
      assert screen(finished) =~ "Compacting..."
    end

    test "a queued prompt waits for a queued compact command to finish" do
      queued =
        working()
        |> type("/compact")
        |> press("tab")
        |> press("tab")
        |> type("follow-up")
        |> press("tab")

      compacting = info(queued, {:finished, :stop})
      assert_receive :compacting
      assert compacting.history.queued == ["follow-up"]
      refute_receive {:prompted, "follow-up"}, 20
      assert_receive {:compaction_result, result}

      assert {:noreply, resumed} =
               TUI.handle_info({:compaction_result, result}, compacting)

      assert_receive {:prompted, "follow-up"}
      assert resumed.history.queued == []
    end

    test "Enter steers now; Tab queues and submits only after a successful finish" do
      state = working() |> type("steer now") |> press("enter")
      assert_receive {:steered, "steer now"}
      assert %{text: "steer now"} = state.tools.pending_steer
      assert screen(state) =~ "Steer · queued for parent’s next request"
      refute screen(state) =~ "noted, will pass it on"

      id = state.tools.pending_steer.id
      stale = info(state, {:entry, %{type: :request, payload: %{"entry_ids" => []}}})
      assert stale.tools.pending_steer == state.tools.pending_steer
      delivered = info(stale, {:entry, %{type: :request, payload: %{"entry_ids" => [id]}}})
      assert Enum.any?(delivered.lines, &(&1 == {:steer, :sent, "steer now"}))
      assert screen(delivered) =~ "Steer · included in parent model request"

      queued = delivered |> type("next prompt") |> press("tab")
      refute_receive {:prompted, "next prompt"}, 20

      finished = info(queued, {:finished, :stop})
      assert_receive {:prompted, "next prompt"}
      assert finished.history.queued == []
      assert finished.conversation.busy?
      assert Enum.any?(finished.lines, &(&1 == {:you, "next prompt"}))
    end

    test "the queued message can be revised or unstaged" do
      queued = working() |> type("first draft") |> press("tab")
      revising = press(queued, "e", ["alt"])
      assert revising.history.queued == []
      assert typed(revising) == "first draft"

      updated = revising |> type("!") |> press("tab")
      assert updated.history.queued == ["first draft!"]

      unstaged = press(updated, "u", ["alt"])
      assert unstaged.history.queued == []
      refute status_row(unstaged) =~ "queued for next turn"
    end

    test "numbered queued prompts can be selected, revised, and sent in order" do
      queued =
        working()
        |> type("first queued prompt")
        |> press("tab")
        |> type("second queued prompt")
        |> press("tab")
        |> type("third queued prompt")
        |> press("tab")

      assert queued.history.queued == [
               "first queued prompt",
               "second queued prompt",
               "third queued prompt"
             ]

      assert screen(queued) =~ "1. first queued prompt"
      assert screen(queued) =~ "2. second queued prompt"
      assert screen(queued) =~ "3. third queued prompt"

      selected = press(queued, "2", ["alt"])
      assert selected.history.queued_selected == 2
      revising = press(selected, "e", ["alt"])
      assert typed(revising) == "second queued prompt"
      assert revising.history.queued == ["first queued prompt", "third queued prompt"]

      restaged = revising |> type(" updated") |> press("tab")

      assert restaged.history.queued == [
               "first queued prompt",
               "second queued prompt updated",
               "third queued prompt"
             ]

      first = info(restaged, {:finished, :stop})
      assert_receive {:prompted, "first queued prompt"}
      assert first.history.queued == ["second queued prompt updated", "third queued prompt"]

      second = info(first, {:finished, :stop})
      assert_receive {:prompted, "second queued prompt updated"}
      assert second.history.queued == ["third queued prompt"]
    end

    test "the queue stops at nine without losing the draft" do
      queued =
        Enum.reduce(1..9, working(), fn number, state ->
          state |> type("prompt #{number}") |> press("tab")
        end)

      full = queued |> type("the tenth") |> press("tab")
      assert length(full.history.queued) == 9
      assert typed(full) == "the tenth"
      assert status_row(full) =~ "queue full (9)"

      selected = press(full, "5", ["alt"])
      unstaged = press(selected, "u", ["alt"])
      assert length(unstaged.history.queued) == 8
      refute "prompt 5" in unstaged.history.queued
    end

    test "a waiting steer can be revoked with Cmd+Z, and a second steer waits" do
      pending = working() |> type("do this first") |> press("enter")
      assert_receive {:steered, "do this first"}

      blocked = pending |> type("another steer") |> press("enter")
      assert typed(blocked) == "another steer"
      assert status_row(blocked) =~ "one steer is already waiting"
      refute_receive {:steered, "another steer"}, 20

      revoked = press(blocked, "z", ["super"])
      assert status_row(revoked) =~ "steer revoked"
      refute revoked.tools.pending_steer
      assert typed(revoked) == "another steer"

      sent = press(revoked, "enter")
      assert_receive {:steered, "another steer"}
      assert %{text: "another steer"} = sent.tools.pending_steer
    end

    test "a parent steer stays visible through multiple tool results until its request" do
      state =
        working()
        |> info({:tool_call, %{id: "delegate-1", name: "delegate", arguments: %{}}})
        |> info({:tool_call, %{id: "delegate-2", name: "delegate", arguments: %{}}})
        |> type("use the queued path")
        |> press("enter")

      assert_receive {:steered, "use the queued path"}
      assert %{id: id, text: "use the queued path"} = state.tools.pending_steer
      assert screen(state) =~ "Steer · queued for parent’s next request"
      assert screen(state) =~ "use the queued path"

      blocked = state |> type("another instruction") |> press("enter")
      assert typed(blocked) == "another instruction"
      assert screen(blocked) =~ "use the queued path"

      state =
        Enum.reduce(["delegate-2", "delegate-1"], blocked, fn call_id, state ->
          settled =
            info(
              state,
              {:entry,
               %{
                 type: :tool_result,
                 payload: %{
                   "call_id" => call_id,
                   "name" => "delegate",
                   "output" => "done"
                 }
               }}
            )

          assert screen(settled) =~ "use the queued path"
          assert %{id: ^id} = settled.tools.pending_steer
          settled
        end)

      delivered = info(state, {:entry, %{type: :request, payload: %{"entry_ids" => [id]}}})
      assert delivered.tools.pending_steer == nil
      assert Enum.count(delivered.lines, &(&1 == {:steer, :sent, "use the queued path"})) == 1

      steer = Enum.find_index(delivered.lines, &(&1 == {:steer, :sent, "use the queued path"}))
      heading = Enum.find_index(delivered.lines, &match?({:tool_heading, _, _, _, _}, &1))
      assert is_integer(heading) and steer < heading
    end

    test "a stopped turn holds its queued message for revision" do
      queued = working() |> type("later") |> press("tab")
      stopped = info(queued, {:finished, :cancelled})

      refute_receive {:prompted, "later"}, 20
      assert stopped.history.queued == ["later"]
      assert status_row(stopped) =~ "queued after stopped turn"
      assert typed(press(stopped, "e", ["alt"])) == "later"
    end

    test "revision after cancellation saves in place and Escape restores the original" do
      stopped =
        working()
        |> type("first")
        |> press("tab")
        |> type("second")
        |> press("tab")
        |> info({:finished, :cancelled})

      revising = stopped |> press("1", ["alt"]) |> press("e", ["alt"])
      assert status_row(revising) =~ "editing queued #1"
      restored = revising |> type(" modified") |> press("esc")
      assert restored.history.queued == ["first", "second"]

      revised =
        stopped |> press("1", ["alt"]) |> press("e", ["alt"]) |> type(" modified") |> press("tab")

      assert revised.history.queued == ["first modified", "second"]
    end

    test "a steer that never reaches another model request is marked honestly" do
      pending = working() |> type("do this first") |> press("enter")
      stopped = info(pending, {:finished, :cancelled})

      assert Enum.any?(stopped.lines, &(&1 == {:steer, :not_sent, "do this first"}))
      assert screen(stopped) =~ "Steer · turn stopped before delivery"
    end

    test "a normal stop can leave a steer waiting for the next prompt" do
      pending = working() |> type("do this first") |> press("enter")
      stopped = info(pending, {:finished, :stop})

      assert %{text: "do this first"} = stopped.tools.pending_steer
    end
  end

  defmodule HeldDelegate do
    @moduledoc false
    @behaviour Lemieux.Tool
    def name, do: "delegate"
    def description, do: "A local delegate fixture"
    def schema, do: %{"type" => "object"}
    def run(_arguments, _context), do: {:ok, "child result"}
  end

  @tag :tmp_dir
  test "a held delegate passes the visible steer exactly once to the parent", ctx do
    owner = self()

    hold = fn _call, _context ->
      send(owner, {:delegate_waiting, self()})

      receive do
        :release -> :allow
      end
    end

    script = [
      Scripted.tool_call("delegate-1", "delegate", %{}),
      Scripted.complete("Finished")
    ]

    {session, provider} =
      SessionFixtures.start_session(SessionFixtures.runtime(ctx), script,
        tools: [HeldDelegate],
        hooks: [before_tool_call: hold]
      )

    id = Lemieux.Session.id(session)
    started = command(tui(session: session, id: id) |> sized(), "Do the task")
    assert_receive {:delegate_waiting, task}
    assert_receive {:lemieux, ^id, {:tool_call, call}}

    waiting = info(started, {:tool_call, call}) |> command("Change approach")
    assert Lemieux.Session.info(session).queued_steers == ["Change approach"]
    assert screen(waiting) =~ "Steer · queued for parent’s next request"
    assert screen(waiting) =~ "Change approach"

    send(task, :release)
    delivered = settle(waiting)
    assert delivered.tools.pending_steer == nil
    assert screen(delivered) =~ "Steer · included in parent model request"
    assert [_first, parent] = Scripted.requests(provider)
    assert Enum.count(parent.entries, &(&1.payload["text"] == "Change approach")) == 1

    # A key can reach the screen before the already-ended session's finish event.
    stale = started |> command("Keep this draft")
    assert typed(stale) == "Keep this draft"
    assert status_row(stale) =~ "turn ended"
    assert Lemieux.Session.info(session).queued_steers == []
  end

  describe "pressing enter" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      {session, provider} =
        SessionFixtures.start_session(SessionFixtures.runtime(tmp), [Scripted.complete("hi")])

      %{session: session, provider: provider, tmp: tmp}
    end

    test "/reflect dispatches from the TUI without blocking input", %{
      session: session,
      provider: provider
    } do
      state = tui(session: session) |> type("/reflect") |> press("enter")
      assert {:noreply, sent} = TUI.handle_event(key("enter"), state)
      assert sent.conversation.busy?
      assert typed(sent) == ""
      assert_receive {:reflection_result, :ok}
      id = Lemieux.Session.id(session)
      assert_receive {:lemieux, ^id, {:finished, :stop}}
      assert [request] = Scripted.requests(provider)
      assert request.tools == []
      assert request.system =~ "/reflect workflow"
    end

    test "/reflect opportunities asks for the opportunity mode", %{
      session: session,
      provider: provider
    } do
      state = tui(session: session) |> type("/reflect opportunities")
      assert {:noreply, sent} = TUI.handle_event(key("enter"), state)

      assert sent.conversation.reflecting == :opportunities
      refute {:you, "/reflect opportunities"} in sent.lines

      assert [{:command, %{label: "/reflect", value: "Looking for opportunities", hint: hint}}] =
               sent.lines

      assert hint =~ "feedback"
      assert_receive {:reflection_result, :ok}
      id = Lemieux.Session.id(session)
      assert_receive {:lemieux, ^id, {:finished, :stop}}
      assert [request] = Scripted.requests(provider)
      assert request.system =~ "OUTPUT CONTRACT"
    end

    test "/feedback captures without prompting the model", %{
      session: session,
      provider: provider,
      tmp: tmp
    } do
      ledger = Lemieux.Feedback.Store.JSONL.new(Path.join(tmp, "ledger"))

      state =
        tui(session: session, id: Lemieux.Session.id(session))
        |> Map.put(:feedback_opts, feedback_store: ledger)
        |> type("/feedback the formatter never ran")

      assert {:noreply, asking} = TUI.handle_event(key("enter"), state)
      assert {{:feedback_anchors, []}, closed} = workflow_reply(asking)

      # An empty session has nothing to point at, and says so rather than
      # inventing an anchor or sending the words to the model.
      assert Enum.any?(closed.lines, &match?({:lmx, "nothing to anchor" <> _rest}, &1))
      refute closed.conversation.busy?
      assert Scripted.requests(provider) == []
    end

    test "blank feedback replies take defaults ahead of a failed queue and never echo empty chat",
         ctx do
      ledger = Lemieux.Feedback.Store.JSONL.new(Path.join(ctx.tmp, "ledger"))

      state =
        tui(
          session: ctx.session,
          id: Lemieux.Session.id(ctx.session),
          feedback_opts: [feedback_store: ledger]
        )

      exchange = state |> command("say hi") |> settle()
      asking = command(exchange, "/feedback add a test")
      assert {{:feedback_anchors, [_ | _]}, state} = workflow_reply(asking)
      state = put_in(state.history[:queue_failed?], true)

      done =
        Enum.reduce([:anchor, :type, :scope, :durability], state, fn step, state ->
          assert TUI.Wizard.current(state.modal).id == step
          press(state, "enter")
        end)

      assert done.conversation.feedback == nil
      refute {:you, ""} in done.lines
      assert done.modal.review?
      assert done.lines == exchange.lines
      assert screen(done) =~ "add a test"
      assert {{:feedback_result, {:ok, id}}, saved} = done |> press("enter") |> workflow_reply()
      assert saved.modal == nil
      assert {:ok, [record | _]} = Lemieux.Feedback.Store.read(ledger, id)
      assert record.type == :unknown
      assert record.scope == :project
      assert record.durability == :one_off
      assert length(Scripted.requests(ctx.provider)) == 1
    end

    test "/feedback writes the answers a person gave to the ledger", %{
      session: session,
      tmp: tmp
    } do
      ledger = Lemieux.Feedback.Store.JSONL.new(Path.join(tmp, "ledger"))
      id = Lemieux.Session.id(session)

      state =
        tui(session: session, id: id)
        |> Map.put(:feedback_opts, feedback_store: ledger)

      # One turn first, so there is a moment to point at.
      assert {:noreply, state} = TUI.handle_event(key("enter"), type(state, "say hi"))
      state = settle(state)

      assert {{:feedback_anchors, [_ | _]}, state} =
               state |> command("/feedback") |> workflow_reply()

      state =
        Enum.reduce(["it should have run the formatter", "1", "bug", "task", "always"], state, fn
          line, state ->
            {:noreply, next} = TUI.handle_event(key("enter"), type(state, line))
            next
        end)

      assert state.modal.review?

      assert {{:feedback_result, {:ok, feedback_id}}, saved} =
               state |> press("enter") |> workflow_reply()

      assert screen(saved) =~ "captured"

      assert {:ok, revisions} = Lemieux.Feedback.Store.read(ledger, feedback_id)
      assert [captured, interpreted] = revisions
      assert captured.raw_text == "it should have run the formatter"
      assert captured.type == :bug
      assert captured.scope == :task
      assert captured.durability == :standing_rule
      assert captured.provenance["session_id"] == id
      assert [%{"questions_asked" => 3}] = interpreted.interpretations

      # The complaint is evidence about the run, not another turn in it.
      {:ok, entries} = Lemieux.Store.read(JSONL.new(tmp), id)
      texts = for %{type: :user, payload: payload} <- entries, do: payload["text"]
      assert texts == ["say hi"]
      assert Enum.any?(entries, &(&1.id == captured.provenance["entry_id"]))
    end

    test "sends and echoes what was typed and empties the box", %{session: session} do
      state = tui(session: session) |> type("say hi")

      assert {:noreply, sent} = TUI.handle_event(key("enter"), state)

      assert typed(sent) == ""
      assert screen(sent) =~ "say hi"
      assert sent.conversation.busy?
      assert sent.history.entries == ["say hi"]

      # The scripted agent dies with the test, before ExUnit stops the session.
      SessionFixtures.await_stop(session)
    end

    test "invokes a user skill as a slash command without echoing its expanded body", %{
      session: session,
      provider: provider,
      tmp: tmp
    } do
      path =
        LemieuxTest.SkillFixtures.write_skill(
          Path.join(tmp, "skills"),
          "inspect-file",
          "Review one file.",
          "Review $ARGUMENTS carefully."
        )

      assert {:ok, skill} = Skill.read(path)
      state = tui(session: session, skills: [skill]) |> type("/inspect-file lib/example.ex")

      assert {:noreply, sent} = TUI.handle_event(key("enter"), state)
      assert screen(sent) =~ "/inspect-file lib/example.ex"
      refute screen(sent) =~ "Review lib/example.ex carefully"
      ref = sent.references.skill_load.task.ref
      assert_receive {^ref, result}
      assert {:noreply, _loaded} = TUI.handle_info({ref, result}, sent)

      id = Lemieux.Session.id(session)
      assert_receive {:lemieux, ^id, {:finished, :stop}}
      assert [%{entries: entries}] = Scripted.requests(provider)

      assert Enum.any?(
               entries,
               &(&1.type == :user and &1.payload["text"] =~ "Review lib/example.ex carefully")
             )
    end

    test "built-in slash commands win a colliding skill name", %{session: session, tmp: tmp} do
      path =
        LemieuxTest.SkillFixtures.write_skill(
          Path.join(tmp, "skills"),
          "help",
          "Replace help.",
          "COLLIDING SKILL"
        )

      assert {:ok, skill} = Skill.read(path)

      state = tui(session: session, skills: [skill]) |> type("/help")
      assert {:noreply, completed} = TUI.handle_event(key("enter"), state)
      assert completed.modal.title == "Help"
      assert screen(completed) =~ "/model"
      refute Enum.any?(completed.modal.sections, fn {tab, _} -> tab == "Skills" end)
      refute screen(completed) =~ "COLLIDING SKILL"
    end

    test "leaves one blank row between the previous answer and the next prompt", %{
      session: session
    } do
      state = tui(session: session, lines: [{:model, "finished"}]) |> type("next task")

      assert {:noreply, sent} = TUI.handle_event(key("enter"), state)

      assert sent.lines == [
               {:you, "next task"},
               {:space, ""},
               {:model, "finished"}
             ]

      assert screen(sent) =~ ~r/finished\n\n╭─ You ─+\nnext task\n╰─/u

      id = Lemieux.Session.id(session)
      assert_receive {:lemieux, ^id, {:finished, :stop}}
    end

    test "on an empty box does nothing at all", %{session: session} do
      state = tui(session: session)

      assert {:noreply, unchanged} = TUI.handle_event(key("enter"), state)

      refute unchanged.conversation.busy?
      assert unchanged.lines == []
    end

    test "/quit leaves on the highlighted selection", %{session: session} do
      state = tui(session: session) |> type("/quit")

      assert {:stop, _state} = TUI.handle_event(key("enter"), state)
    end

    # `/mcp` opens the takeover in one press, without echoing a command.
    test "/mcp surfaces configured-server status", %{session: session} do
      state = tui(session: session) |> type("/mcp")

      assert {:noreply, shown} = TUI.handle_event(key("enter"), state)
      assert typed(shown) == ""
      assert screen(shown) =~ "No MCP servers configured"
      assert %{statuses: [], selected: 0, mode: :list} = shown.tools.mcp_flow
      [{_, transcript_rect} | _] = TUI.render(shown, @frame)

      {_, panel_rect} =
        Enum.find(TUI.render(shown, @frame), fn
          {%ExRatatui.Widgets.Block{title: " MCP servers "}, _rect} -> true
          _widget -> false
        end)

      assert panel_rect.height < @frame.height
      assert panel_rect.y > transcript_rect.y
      refute Enum.any?(shown.lines, &(&1 == {:you, "/mcp"}))
      assert press(shown, "esc").tools.mcp_flow == nil
    end

    test "empty and busy server lists leave the composer and session alone", %{session: session} do
      state = tui(session: session) |> command("/mcp")

      for key <- ~w(enter r o d D z) do
        assert press(state, key).tools.mcp_flow == state.tools.mcp_flow
      end

      busy = put_in(state.tools.mcp_flow.busy?, true)
      assert press(busy, "esc").tools.mcp_flow == busy.tools.mcp_flow
      assert press(busy, "a").tools.mcp_flow == busy.tools.mcp_flow
      state = state |> type("a") |> press("enter")
      assert is_binary(state.tools.mcp_flow.questionnaire.notice)
      cancelled = state |> type("draft-name") |> press("esc")
      assert cancelled.tools.mcp_flow.mode == :list
      assert typed(cancelled) == ""
    end

    test "mouse navigation is bounded and only the current inspection can replace the tools" do
      alias Lemieux.TUI.MCPInteraction
      session = fake_session(snapshot("01MCPCURRENT"))
      state = tui(session: session) |> command("/mcp")

      flow =
        Map.merge(state.tools.mcp_flow, %{
          mode: :tools,
          inspection_name: "target",
          inspection_token: make_ref(),
          tool_selected: 0,
          detail_scroll: 5,
          inspection: %{tools: [%{}, %{}]}
        })

      state = put_in(state.tools.mcp_flow, flow)
      scroll = %ExRatatui.Event.Mouse{kind: "scroll_down", x: 0, y: 0}
      assert {:noreply, moved} = MCPInteraction.mouse(scroll, state)
      assert moved.tools.mcp_flow.tool_selected == 1
      assert moved.tools.mcp_flow.detail_scroll == 0
      assert {:noreply, ^moved} = MCPInteraction.mouse(scroll, moved)
      assert {:noreply, ^moved} = MCPInteraction.mouse(%{scroll | kind: "move"}, moved)
      assert {:noreply, ^moved} = MCPInteraction.key(key("z"), moved, %{})

      token = moved.tools.mcp_flow.inspection_token

      assert {:noreply, ^moved} =
               MCPInteraction.inspection_result(moved, session, "old", token, {:error, :closed})

      assert {:noreply, failed} =
               MCPInteraction.inspection_result(
                 moved,
                 session,
                 "target",
                 token,
                 {:error, :closed}
               )

      assert %{tools: [], server: %{status: :failed, error: reason}} =
               failed.tools.mcp_flow.inspection

      assert reason =~ "closed"
    end

    test "connection notices distinguish saved settings, disabled servers and available tools" do
      alias Lemieux.TUI.MCPInteraction
      add = {:mcp_add, "project", "local"}
      reconnect = {:mcp_reconnect, "local"}

      for {status, on_add, on_retry} <- [
            {%{error: "offline"}, "connection failed: offline", "local: offline"},
            {%{tool_count: 0}, "no tools", "no tools"},
            {%{tool_count: 1}, "1 tool available", "connected with 1 tool."},
            {%{tool_count: 0, enabled?: false}, "off for this session", "off for this session"},
            {%{tool_count: 3}, "3 tools available", "connected with 3 tools"}
          ] do
        statuses = [%{name: "other", tool_count: 5}, Map.put(status, :name, "local")]
        assert MCPInteraction.result_notice(add, :ok, statuses) =~ on_add
        assert MCPInteraction.result_notice(reconnect, :ok, statuses) =~ on_retry
      end

      assert MCPInteraction.result_notice(reconnect, :ok, [%{name: "local", enabled?: false}]) =~
               "off"

      disabled = [%{name: "local", enabled?: false, tool_count: 0}]

      assert MCPInteraction.result_notice(reconnect, {:error, :server_disabled}, disabled) =~
               "Press o"

      refute MCPInteraction.result_notice(reconnect, {:error, :server_disabled}, []) =~ "Press o"
      assert MCPInteraction.result_notice({:mcp_toggle, "local", true}, :ok, []) =~ "local is on"
      assert MCPInteraction.result_notice(add, :ok, []) == "Saved local to project."
      assert MCPInteraction.result_notice(reconnect, :ok, []) == "MCP status refreshed."
    end

    test "MCP inspection preserves both selections and scrolls nested schemas" do
      schema = %{
        "type" => "object",
        "required" => ["path"],
        "properties" =>
          Map.new(
            1..50,
            &{"field#{&1}",
             %{"type" => "object", "properties" => %{"path" => %{"type" => "string"}}}}
          )
      }

      tools =
        for name <- ["read", "write"],
            do: %{
              name: name,
              model_name: "two__#{name}",
              description: String.duplicate("Long description. ", 30),
              input_schema: schema,
              reason: nil,
              enabled?: true
            }

      statuses =
        for name <- ["one", "two"],
            do: %{name: name, transport: "http", tool_count: 2, enabled?: true, error: nil}

      stdio = %{
        pending: [
          %{request_id: 7, tool?: true, progress_count: 1, silence_ms: 920, timeout_ms: 15_000}
        ],
        recent: [%{request_id: 6, tool?: true, phase: :timed_out, late_response?: true}]
      }

      session =
        fake_session(snapshot("01INSPECT"),
          mcp_statuses: statuses,
          mcp_inspections: %{
            "two" =>
              {:ok,
               %{
                 server: %{name: "two", status: :connected},
                 tools: tools,
                 notices: [],
                 stdio: stdio
               }}
          }
        )

      state = tui(session: session) |> command("/mcp") |> press("down") |> press("enter")
      assert state.tools.mcp_flow.mode == :tools
      assert_receive {:mcp_inspection, ^session, "two", _, _} = result
      assert {:noreply, state} = TUI.handle_info(result, state)
      assert screen(state) =~ "read"
      assert screen(state) =~ "Request 7 · awaiting reply after progress"
      assert screen(state) =~ "920ms silent of 15s"
      assert screen(state) =~ "Request 6 · timed out · reply arrived afterwards"
      state = state |> press("down") |> press("enter")
      assert screen(state) =~ "Model name: two__write"
      state = Enum.reduce(1..10, state, fn _, acc -> press(acc, "page_down") end)
      assert state.tools.mcp_flow.detail_scroll > 0
      assert screen(state) =~ "field"
      state = press(state, "esc")
      assert state.tools.mcp_flow.tool_selected == 1
      state = press(state, "esc")
      assert state.tools.mcp_flow.mode == :list
      assert state.tools.mcp_flow.selected == 1
    end

    test "/mcp takeover keeps connection errors visible while reconnecting" do
      session =
        fake_session(snapshot("01SESSION"),
          mcp_statuses: [
            %{name: "github", transport: "http", tool_count: 3, enabled?: true, error: nil},
            %{
              name: "local",
              transport: "stdio",
              tool_count: 0,
              enabled?: true,
              error: "the server offered no tools"
            }
          ]
        )

      state = tui(session: session) |> command("/mcp")
      assert state.tools.mcp_flow.selected == 0
      assert screen(state) =~ "github  ·  http  ·  3 tools"
      assert screen(state) =~ "local  ·  stdio  ·  0 tools"

      selected = press(state, "down")
      assert screen(selected) =~ "Connection error: the server offered no tools"
      reconnecting = press(selected, "r")
      assert reconnecting.tools.mcp_flow.busy?
      assert screen(reconnecting) =~ "Working…"
      painted = screen_at(reconnecting, @frame)
      assert painted =~ "Connection error: the server offered no tools"
      assert painted =~ "Working…"
      refute Enum.any?(reconnecting.lines, &match?({:lmx, "MCP reconnect" <> _}, &1))

      token = reconnecting.tools.mcp_flow.pending_token
      assert_receive {:reconnected_mcp, "local"}

      assert_receive {:mcp_ui_result, ^session, ^token, {:mcp_reconnect, "local"}, :ok, _, _} =
                       result

      assert {:noreply, reconnected} = TUI.handle_info(result, reconnecting)
      refute reconnected.tools.mcp_flow.busy?
    end

    @tag :tmp_dir
    test "a adds a pasted HTTP server in the takeover and writes project config", %{tmp_dir: cwd} do
      session = fake_session(snapshot("01MCPFORM"))

      state =
        tui(session: session, cwd: cwd, mcp_config: Path.join(cwd, ".mcp.json"))
        |> command("/mcp")
        |> press("a")

      assert screen(state) =~ "Server name"
      state = state |> type("manual") |> press("enter")
      assert screen(state) =~ "HTTP"
      assert screen(state) =~ "stdio"
      refute screen(state) =~ "Other · type your own answer"
      assert {:noreply, state} = TUI.handle_event(%Paste{content: "stdio"}, state)
      assert typed(state) == ""
      state = press(state, "enter")
      assert screen(state) =~ "Server URL"

      assert {:noreply, state} =
               TUI.handle_event(%Paste{content: "https://example.com/mcp"}, state)

      state = press(state, "enter")
      assert screen(state) =~ "HTTP headers"

      assert {:noreply, state} =
               TUI.handle_event(
                 %Paste{content: ~s({"authorization":"Bearer ${TEST_TOKEN}"})},
                 state
               )

      state = press(state, "enter")
      assert screen(state) =~ "Where should this server be saved?"
      state = state |> press("down") |> press("enter")
      assert screen(state) =~ "Review server configuration"
      assert screen(state) =~ "Save server"
      state = press(state, "enter")
      assert state.tools.mcp_flow.busy?
      assert_receive {:added_mcp, [%{"name" => "manual", "transport" => "http"}]}
      assert_receive {:mcp_add_options, [interactive_auth: true]}
      assert_receive {:mcp_ui_result, ^session, _, _, :ok, statuses, _} = result
      assert {:noreply, finished} = TUI.handle_info(result, state)
      assert %{mode: :list, busy?: false} = finished.tools.mcp_flow
      assert screen(finished) =~ "connection failed: the server offered no tools"
      assert [%{name: "manual"}] = statuses

      assert {:ok,
              [%{"name" => "manual", "url" => "https://example.com/mcp", "headers" => headers}]} =
               MCPConfig.read(Path.join(cwd, ".mcp.json"))

      assert headers == %{"authorization" => "Bearer ${TEST_TOKEN}"}
      refute Enum.any?(finished.lines, &match?({:you, "/mcp"}, &1))
    end

    test "the add questionnaire uses tabs and keeps a draft when moving between them" do
      state = tui(session: fake_session(snapshot("01MCPTABS"))) |> command("/mcp") |> press("a")

      assert Enum.any?(TUI.render(state, @frame), fn {widget, _rect} ->
               match?(%Tabs{}, widget)
             end)

      state = state |> type("draft-name") |> press("tab")
      assert screen(state) =~ "How does Lemieux connect"
      assert typed(state) == ""
      assert state.tools.mcp_flow.questionnaire.selected == 0
      assert press(press(state, "down"), "down").tools.mcp_flow.questionnaire.selected == 0

      state = press(state, "back_tab")
      assert typed(state) == "draft-name"
      assert screen(state) =~ "Server name"
    end

    test "o toggles a default server only in the current session" do
      session =
        fake_session(snapshot("01MCPOFF"),
          mcp_statuses: [
            %{name: "default", transport: "http", tool_count: 2, enabled?: true, error: nil}
          ]
        )

      state = tui(session: session) |> command("/mcp") |> press("o")
      assert_receive {:mcp_enabled, "default", false}
      assert_receive {:mcp_ui_result, ^session, _, _, :ok, _, _} = result
      assert {:noreply, off} = TUI.handle_info(result, state)
      assert screen(off) =~ "default is off for this session"
      refute screen(off) =~ "Off for this session"
      assert screen(press(off, "down")) =~ "Off for this session"
      refute Enum.any?(off.lines, &match?({:lmx, "MCP" <> _}, &1))
    end

    test "d confirms removal inside the takeover" do
      session =
        fake_session(snapshot("01MCPREMOVE"),
          mcp_statuses: [
            %{name: "default", transport: "http", tool_count: 2, enabled?: true, error: nil}
          ]
        )

      state = tui(session: session) |> command("/mcp") |> press("d")
      assert screen(state) =~ "Press d again to remove default"
      refute_received {:removed_mcp, "default"}

      removing = press(state, "d")
      assert removing.tools.mcp_flow.busy?
      assert_receive {:removed_mcp, "default"}
      assert_receive {:mcp_ui_result, ^session, _, _, :ok, _, _} = result
      assert {:noreply, removed} = TUI.handle_info(result, removing)
      assert %{statuses: [], mode: :list} = removed.tools.mcp_flow
      refute Enum.any?(removed.lines, &match?({:lmx, "MCP" <> _}, &1))
    end

    @tag :tmp_dir
    test "Shift+D deletes a configured server and removes it from this session", %{tmp_dir: cwd} do
      path = Path.join(cwd, ".mcp.json")

      File.write!(
        path,
        ~s({"mcpServers":{"delete":{"url":"https://delete.example/mcp"},"keep":{"url":"https://keep.example/mcp"}}})
      )

      session =
        fake_session(snapshot("01MCPDELETE"),
          mcp_statuses: [
            %{name: "delete", transport: "http", tool_count: 1, enabled?: true, error: nil},
            %{name: "keep", transport: "http", tool_count: 1, enabled?: true, error: nil}
          ]
        )

      state = tui(session: session, mcp_config: path) |> command("/mcp") |> press("d", ["shift"])
      assert screen(state) =~ "Press Shift+D again to delete delete"
      refute_received {:removed_mcp, "delete"}

      deleting = press(state, "d", ["shift"])
      assert deleting.tools.mcp_flow.busy?
      assert_receive {:removed_mcp, "delete"}
      assert_receive {:mcp_ui_result, ^session, _, _, :ok, _, _} = result
      assert {:noreply, deleted} = TUI.handle_info(result, deleting)
      assert screen(deleted) =~ "deleted from"
      assert {:ok, [%{"name" => "keep"}]} = MCPConfig.read(path)
    end

    @tag :tmp_dir
    test "Shift+D leaves the session connected when its config is missing", %{tmp_dir: cwd} do
      path = Path.join(cwd, ".mcp.json")

      session =
        fake_session(snapshot("01MCPNOCONFIG"),
          mcp_statuses: [
            %{name: "default", transport: "http", tool_count: 1, enabled?: true, error: nil}
          ]
        )

      deleting =
        tui(session: session, mcp_config: path) |> command("/mcp") |> press("D") |> press("D")

      assert_receive {:mcp_ui_result, ^session, _, _, {:error, _}, statuses, _} = result
      refute_received {:removed_mcp, "default"}
      assert {:noreply, shown} = TUI.handle_info(result, deleting)
      assert [%{name: "default"}] = statuses
      assert screen(shown) =~ "could not read"
    end

    @tag :tmp_dir
    test "a accepts pasted stdio arguments and environment in the same screen", %{tmp_dir: cwd} do
      session = fake_session(snapshot("01MCPSTDIO"))
      path = Path.join(cwd, ".mcp.json")

      state =
        tui(session: session, mcp_config: path)
        |> command("/mcp")
        |> press("a")
        |> type("local")
        |> press("enter")
        |> press("down")
        |> press("enter")
        |> type("python3")
        |> press("enter")

      assert {:noreply, state} = TUI.handle_event(%Paste{content: ~s(["-m","server"])}, state)
      state = press(state, "enter")
      assert screen(state) =~ "Environment as JSON object"

      assert {:noreply, state} =
               TUI.handle_event(%Paste{content: ~s({"TOKEN":"${MCP_TOKEN}"})}, state)

      # The environment, then "This repository" rather than the default
      # session-only connection, then the review.
      state = state |> press("enter") |> press("down") |> press("enter") |> press("enter")
      assert_receive {:added_mcp, [%{"name" => "local", "args" => ["-m", "server"]}]}
      assert_receive {:mcp_ui_result, ^session, _, _, :ok, _, _}

      assert {:ok, [%{"name" => "local", "env" => %{"TOKEN" => "${MCP_TOKEN}"}}]} =
               MCPConfig.read(path)

      assert state.tools.mcp_flow.busy?
    end

    test "history keeps at most 50 nonblank submitted inputs", %{session: session} do
      history = for n <- 1..50, do: "message #{n}"
      state = tui(session: session, history: history) |> type("newest")

      assert {:noreply, sent} = TUI.handle_event(key("enter"), state)
      assert length(sent.history.entries) == 50
      assert Elixir.List.first(sent.history.entries) == "newest"
      refute "message 50" in sent.history.entries

      blank = tui() |> type("   ") |> press("enter")
      assert blank.history.entries == []

      id = Lemieux.Session.id(session)
      assert_receive {:lemieux, ^id, {:finished, :stop}}
    end
  end

  describe "input history" do
    test "up walks older inputs and down restores the draft" do
      state = tui(history: ["third", "second", "first"]) |> type("unfinished")

      newest = press(state, "up")
      assert typed(newest) == "third"

      older = press(newest, "up")
      assert typed(older) == "second"
      assert older |> press("down") |> typed() == "third"

      restored = older |> press("down") |> press("down")
      assert typed(restored) == "unfinished"
      assert restored.history.index == nil
    end

    test "completion navigation takes precedence over history" do
      state = tui(history: ["old message"]) |> type("/co") |> press("down")

      assert typed(state) == "/co"
      assert suggestions(state).selected == 1
      assert state.history.index == nil
    end

    test "historical slash commands do not interrupt up and down traversal" do
      state = tui(history: ["latest", "/compact", "oldest"]) |> type("unfinished")

      latest = press(state, "up")
      command = press(latest, "up")

      assert typed(command) == "/compact"
      assert caret(command) == {0, 8}
      assert suggestions(command) == nil

      oldest = press(command, "up")
      assert typed(oldest) == "oldest"

      assert oldest |> press("down") |> typed() == "/compact"
      assert oldest |> press("down") |> press("down") |> typed() == "latest"

      restored = oldest |> press("down") |> press("down") |> press("down")
      assert typed(restored) == "unfinished"
      assert caret(restored) == {0, 10}
      assert restored.history.index == nil
    end
  end

  describe "copy command" do
    test "copies the complete latest textual assistant entry" do
      entries = [
        Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => "older"}]}),
        Entry.new(:assistant, %{
          "content" => [
            %{"type" => "text", "text" => "latest first"},
            %{"type" => "text", "text" => "latest second"}
          ]
        }),
        Entry.new(:assistant, %{
          "content" => [],
          "tool_calls" => [%{"id" => "read-1", "name" => "read", "arguments" => %{}}]
        })
      ]

      session = fake_session(snapshot("01SESSION", entries))
      copied = tui(session: session, clipboard: copying()) |> command("/copy")

      assert_receive {:copied, "latest first\nlatest second"}
      assert_receive {:copy_result, :ok} = result
      {:noreply, copied} = TUI.handle_info(result, copied)
      assert screen(copied) =~ "copied the latest agent response"
    end

    test "copies rendered diagrams by default and original fences with source" do
      original = "Request path\n\n```mermaid\nflowchart LR\nA[API] -->|request| B[Worker]\n```"
      entry = Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => original}]})
      session = fake_session(snapshot("01SESSION", [entry]))
      state = sized(tui(session: session, clipboard: copying()))
      copied = command(state, "/copy")
      assert_receive {:copied, rendered}
      assert rendered =~ "```text"
      assert rendered =~ "─"
      assert rendered =~ "Worker"
      refute rendered =~ "flowchart"
      assert_receive {:copy_result, :ok} = result
      {:noreply, copied} = TUI.handle_info(result, copied)
      assert screen(copied) =~ "copied the latest agent response"
      _state = command(copied, "/copy source")
      assert_receive {:copied, ^original}
      assert_receive {:copy_result, :ok}
    end

    test "a held clipboard callback leaves the composer responsive" do
      entry = Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => "answer"}]})
      session = fake_session(snapshot("01SESSION", [entry]))
      owner = self()

      state =
        tui(
          session: session,
          clipboard: fn _text ->
            send(owner, {:copy_started, self()})

            receive do
              :release_copy -> :ok
            after
              :timer.minutes(1) -> flunk("clipboard was not released")
            end
          end
        )
        |> type("/copy")
        |> press("enter")

      assert_receive {:copy_started, worker}
      ref = Process.monitor(worker)
      state = type(state, "next prompt")
      assert typed(state) == "next prompt"
      send(worker, :release_copy)
      assert_receive {:copy_result, :ok}
      assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
    end

    test "explains when there is no agent response to copy" do
      session = fake_session(snapshot("01SESSION"))

      state =
        tui(session: session, clipboard: fn _text -> flunk("nothing should be copied") end)
        |> type("/copy")
        |> press("enter")

      assert_receive {:copy_result, {:error, :not_found}} = result
      {:noreply, state} = TUI.handle_info(result, state)
      assert screen(state) =~ "no agent response to copy"
    end
  end
end
