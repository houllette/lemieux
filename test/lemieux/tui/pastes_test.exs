defmodule Lemieux.TUI.PastesTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.Paste
  alias Lemieux.Providers.Scripted
  alias Lemieux.TUI
  alias Lemieux.TUI.Pastes
  alias LemieuxTest.SessionFixtures

  @log String.duplicate("  λ\n\n", 480)
  @other String.duplicate("b", 2400)
  @label "[2,400 Characters]"

  defp paste(state, text) do
    assert {:noreply, state} = TUI.handle_event(%Paste{content: text}, state)
    state
  end

  test "small and large bracketed pastes count graphemes and normalize line endings" do
    short = String.duplicate("ü", 1000)
    assert typed(paste(tui(), short)) == short
    assert typed(paste(tui(), String.duplicate("👍🏼", 1001))) == "[1,001 Characters]"
    state = paste(tui(), String.replace(@log, "\n", "\r\n"))
    assert typed(state) == @label
    assert screen(state) =~ @label
    assert Pastes.text(state) == @log
  end

  test "movement, deletion and selection treat a marker as a single item" do
    state = tui() |> type("aλz") |> press("left") |> paste(@log)
    assert typed(state) == "aλ" <> @label <> "z"
    assert caret(press(state, "left")) == {0, 2}
    assert caret(press(state, "right")) == {0, 2 + byte_size(@label)}
    assert state |> press("backspace") |> typed() == "aλz"
    restored = press(state, "z", ["ctrl"])
    assert Pastes.text(restored) == "aλ" <> @log <> "z"
    assert restored |> press("left") |> press("delete") |> typed() == "aλz"
    state = tui() |> type("before") |> paste(@other) |> press("left", ["shift"]) |> type("!")
    assert Pastes.text(state) == "before!"
  end

  test "a quick identical second paste expands in place, including in the middle of a line" do
    state = tui(clock: fn -> 0 end) |> type("ab") |> press("left") |> paste(@log)
    state = paste(%{state | clock: fn -> 749 end}, @log)
    assert typed(state) == "a" <> @log <> "b"
    assert Pastes.text(type(state, "!")) == "a" <> @log <> "!b"
  end

  test "deleting a word across whitespace never cuts through a label" do
    for {key, mods} <- [{"w", ["ctrl"]}, {"backspace", ["alt"]}, {"h", ["alt"]}] do
      state = tui() |> type("λ") |> paste(@log) |> type("  ") |> press(key, mods)
      assert typed(state) == "λ"
      assert state |> press("z", ["ctrl"]) |> Pastes.text() == "λ" <> @log <> "  "
    end

    for key <- ["delete", "d"] do
      state = tui() |> type("  ") |> paste(@log) |> type("β") |> press("home")
      assert state |> press(key, ["alt"]) |> typed() == "β"
    end
  end

  test "pasting the literal label over a selection removes its hidden content" do
    state = tui() |> paste(@log) |> press("left", ["shift"]) |> paste(@label)
    assert Pastes.text(state) == @label
  end

  test "a collapsed or empty selection leaves whole-marker deletion in effect" do
    for move <- [
          &press(&1, "end", ["shift"]),
          &(&1 |> press("left", ["shift"]) |> press("right", ["shift"]))
        ] do
      state = tui() |> type("α") |> paste(@log) |> move.() |> press("backspace")
      assert typed(state) == "α"
      assert state |> press("z", ["ctrl"]) |> Pastes.text() == "α" <> @log
    end
  end

  test "a motion blocked at the draft edge keeps the existing selection" do
    for {move, delete} <- [{"left", "delete"}, {"right", "backspace"}] do
      state = tui() |> paste(@log)
      state = if move == "right", do: press(state, "home"), else: state
      state = state |> press(move, ["shift"]) |> press(move) |> press(delete)
      assert typed(state) == ""
      assert state |> press("z", ["ctrl"]) |> Pastes.text() == @log
    end
  end

  test "canceling a history search retains the caret and marker undo history" do
    state = tui() |> paste(@log) |> paste(@other) |> press("left")
    state = state |> press("r", ["ctrl"]) |> type("q") |> press("esc")
    assert caret(state) == {0, byte_size(@label)}
    assert state |> press("z", ["ctrl"]) |> Pastes.text() == @log
  end

  test "redo can bring back the very first marker in a draft" do
    state = tui() |> type("before") |> paste(@log) |> press("z", ["ctrl"])
    assert typed(state) == "before"
    assert state |> press("r", ["shift", "ctrl"]) |> Pastes.text() == "before" <> @log
  end

  test "undo restores the original selection even when its replacement looks identical" do
    for replacement <- [@other, @label, "ordinary text"] do
      state = tui() |> type("λ") |> paste(@log) |> press("left", ["shift"]) |> paste(replacement)
      assert Pastes.text(state) == "λ" <> replacement
      state = press(state, "z", ["ctrl"])
      assert Pastes.text(state) == "λ"
      assert state |> press("z", ["ctrl"]) |> Pastes.text() == "λ" <> @log
    end
  end

  test "kill and yank move a marker's source, including after a word deletion" do
    for remove <- [
          &press(&1, "u", ["ctrl"]),
          &press(&1, "w", ["ctrl"]),
          &(&1 |> press("home") |> press("k", ["ctrl"])),
          &(&1 |> press("left", ["shift"]) |> press("x", ["ctrl"]))
        ] do
      state = tui() |> paste(@log) |> remove.()
      assert typed(state) == ""
      state = state |> paste(@other) |> type("β") |> press("y", ["ctrl"])
      assert typed(state) == @label <> "β" <> @label
      assert Pastes.text(state) == @other <> "β" <> @log
      assert state |> press("z", ["ctrl"]) |> Pastes.text() == @other <> "β"
    end
  end

  test "killing literal marker text replaces the previous yank" do
    state = tui() |> paste(@log) |> press("u", ["ctrl"]) |> paste(@label)
    state = state |> press("u", ["ctrl"]) |> press("y", ["ctrl"])
    assert Pastes.text(state) == @label
  end

  test "a different paste, an expired gesture, moves and intervening edits all insert normally" do
    for {action, next} <- [
          {&Function.identity/1, @other},
          {fn state -> %{state | clock: fn -> 751 end} end, @log},
          {fn state -> state |> press("left") |> press("right") end, @log},
          {fn state -> state |> type("x") |> press("backspace") end, @log}
        ] do
      state = tui(clock: fn -> 0 end) |> paste(@log) |> action.() |> paste(next)
      assert typed(state) == @label <> @label
      assert Pastes.text(state) == @log <> next
    end
  end

  test "two equal-sized pastes, literal marker text and surrounding edits stay in order" do
    state = tui() |> type(@label) |> paste(@log) |> paste(@other) |> press("left")
    state = type(state, "middle")
    assert Pastes.text(state) == @label <> @log <> "middle" <> @other
    state = state |> press("home") |> type("top") |> press("enter", ["shift"])
    assert Pastes.text(state) == "top\n" <> @label <> @log <> "middle" <> @other

    assert state |> press("end") |> press("backspace") |> Pastes.text() ==
             "top\n" <> @label <> @log <> "middle"
  end

  test "clearing a draft never reactivates a marker typed literally" do
    state = tui() |> paste(@log) |> press("esc") |> type(@label)
    assert Pastes.text(state) == @label
  end

  test "pasting over a selected label replaces even a marker of the same length" do
    state = tui() |> paste(@log) |> press("left", ["shift"]) |> paste(@other)
    assert typed(state) == @label
    assert Pastes.text(state) == @other
  end

  test "a command hidden inside a label is revealed for review before sending or staging" do
    for {key, busy?, prefix} <- [{"enter", false, "/"}, {"tab", true, "!"}] do
      state = put_in(tui().conversation.busy?, busy?)
      text = prefix <> @other
      state = state |> paste(text) |> press(key)
      assert typed(state) == text
      assert state.history.queued == []
      assert screen(state) =~ "review"
    end
  end

  test "startup does not report a command as queued while it awaits review" do
    state = put_in(tui().resume.startup_status, :loading)
    state = state |> paste("!" <> @other) |> press("enter")
    assert state.history.queued == []
    assert screen(state) =~ "review the expanded command"
    refute screen(state) =~ "it is sent"

    failed = put_in(tui().resume.startup_status, :failed)
    retry = failed |> type("/model ") |> paste(@other) |> press("enter")
    assert typed(retry) == "/model " <> @other
    assert screen(retry) =~ "review the expanded command"
  end

  test "switching history and back preserves the full unsent draft" do
    state = tui() |> put_in([Access.key!(:history), :entries], ["old"]) |> paste(@log)
    old = press(state, "up")
    assert Pastes.text(old) == "old"
    assert Pastes.text(press(old, "down")) == @log
  end

  test "the queue and external editor see the source, never the compact label" do
    busy = put_in(tui().conversation.busy?, true)
    queued = busy |> paste(@log) |> press("tab")
    assert queued.history.queued == [@log]
    assert typed(queued) == ""

    state =
      tui(editor: fn text -> {:ok, text <> "!"} end)
      |> paste(@log)
      |> TUI.Composer.external_edit()

    assert typed(state) == @log <> "!"
  end

  @tag :tmp_dir
  test "Enter delivers the full indented source to history, transcript and model", ctx do
    {session, provider} =
      SessionFixtures.start_session(SessionFixtures.runtime(ctx), [Scripted.complete("ok")])

    id = Lemieux.Session.id(session)

    state =
      tui(session: session, id: id)
      |> paste(@log)
      |> press("left", ["shift"])
      |> paste(@other)
      |> press("z", ["ctrl"])
      |> press("z", ["ctrl"])
      |> type("check\n")
      |> paste(@other)
      |> press("enter")

    expected = @log <> "check\n" <> @other
    assert state.history.entries == [expected]
    assert typed(state) == ""
    refute screen(state) =~ @label
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert [%{entries: entries}] = Scripted.requests(provider)
    assert Enum.find(entries, &(&1.type == :user)).payload["text"] == expected
    assert Enum.reverse(state.lines) == TUI.Snippets.message(expected)
  end
end
