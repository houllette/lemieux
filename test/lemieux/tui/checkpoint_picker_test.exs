defmodule Lemieux.TUI.CheckpointPickerTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.{Mouse, Resize}
  alias ExRatatui.Frame
  alias Lemieux.{Checkpoint, TUI}
  alias LemieuxTest.Paths

  @moduletag :tmp_dir
  setup {LemieuxTest.CheckpointFixtures, :workspace}

  defp edit(%{store: store, ctx: ctx}, name, text) do
    {:ok, _} = Checkpoint.begin_turn(store, ctx.session_id)
    :ok = Checkpoint.capture(store, ctx, name, tool: "write")
    Paths.write(ctx.cwd, name, text)
    :ok = Checkpoint.record_after(store, ctx, name)
  end

  defp start(%{store: store, work: work}, line, opts \\ []) do
    state = tui([id: "s1", cwd: work, clock: fn -> 0 end] ++ opts)
    state = put_in(state.tool_choices[:checkpoints], store)
    command(state, line)
  end

  defp result(state), do: state |> workflow_reply() |> elem(1)

  defp resize(state, width, height) do
    assert {:noreply, sized} = TUI.handle_event(%Resize{width: width, height: height}, state)
    sized
  end

  defp click(state, label) do
    cells =
      painted_cells(state, %Frame{width: state.terminal.width, height: state.terminal.height})

    cell = label_cell(cells, label)
    event = %Mouse{kind: "down", button: "left", x: cell.col, y: cell.row}
    assert {:noreply, next} = TUI.handle_event(event, state)
    next
  end

  test "rewind selects real turns, reviews each changed path and only y commits", ctx do
    edit(ctx, "lib/one.ex", "one")
    edit(ctx, "two.txt", "two")
    first = start(ctx, "/rewind") |> result()
    assert first.modal.count == 1
    assert screen(first) =~ "Turn 2"
    selected = first |> press("right") |> press("right")
    assert selected.modal.count == 2
    assert screen(selected) =~ "Turn 1"
    assert selected.lines == []
    planned = selected |> press("enter") |> result()
    assert screen(planned) =~ "two.txt"
    assert screen(planned) =~ "lib/one.ex"
    assert screen(planned) =~ "Remove"
    assert press(planned, "left").modal.count == 2
    assert press(planned, "enter") == planned
    assert press(planned, "esc").lines == []
    assert File.read!(Path.join(ctx.work, "two.txt")) == "two"
    too_small = resize(planned, 16, 6)
    assert press(too_small, "y") == too_small

    restored = planned |> press("y") |> result()
    assert restored.modal == nil
    refute File.exists?(Path.join(ctx.work, "lib/one.ex"))
    refute File.exists?(Path.join(ctx.work, "two.txt"))
    assert restored.conversation.pending_context != []
    assert screen(restored) =~ "undid turn"
  end

  test "an undo and redo review later edits, cancel safely and refuse a stale file set", ctx do
    edit(ctx, "note", "mine")
    preview = start(ctx, "/undo") |> result()
    assert screen(preview) =~ "note"
    assert press(preview, "esc").modal == nil
    undone = preview |> press("y") |> result()
    refute File.exists?(Path.join(ctx.work, "note"))

    redo = command(undone, "/redo") |> result()
    assert screen(redo) =~ "Restore"
    Paths.write(ctx.work, "note", "later")
    stopped = redo |> press("y") |> result()
    assert screen(stopped) =~ "changed"
    assert File.read!(Path.join(ctx.work, "note")) == "later"
    conflict = command(stopped, "/redo") |> result()
    assert screen(conflict) =~ "Conflict"
    assert screen(conflict) =~ "changed since the undo"
  end

  test "a conflict reason wraps separately from the exact filename", ctx do
    path = "lib/feature  flags.ex"
    edit(ctx, path, "candidate")
    Paths.write(ctx.work, path, "personal edits")
    shown = ctx |> start("/undo") |> result() |> resize(48, 16)
    view = screen_at(shown, %Frame{width: 48, height: 16})
    assert view =~ "Conflict  #{path}"
    assert view =~ "changed since the agent wrote it"
    assert File.read!(Path.join(ctx.work, path)) == "personal edits"
  end

  test "a narrow selector and click targets survive resize and remapped submit", ctx do
    edit(ctx, "one", "one")
    edit(ctx, "two", "two")
    picker = start(ctx, "/rewind 9", keys: %{"f2" => "submit", "enter" => "newline"})
    assert typed(picker) =~ "/rewind 9"
    picker = picker |> press("backspace") |> press("f2") |> result()
    assert picker.modal.count == 2
    assert screen(picker) =~ "f2"
    small = picker |> resize(30, 12) |> click("−")
    assert small.modal.count == 1
    assert press(small, "enter") == small
    planned = small |> press("f2") |> result()
    assert screen(planned) =~ "two"
    assert press(planned, "esc").modal == nil
    assert File.exists?(Path.join(ctx.work, "two"))
  end

  test "every page precedes a restore, and a stale or busy session cannot confirm it", ctx do
    for n <- 1..7, do: edit(ctx, "notes-#{n}", "text")
    turns = ctx |> start("/rewind") |> result() |> resize(30, 12)
    assert press(turns, "page_up").modal.count == 7
    assert press(turns, "page_down").modal.count == 1
    review = turns |> press("page_up") |> press("enter") |> result()
    assert press(review, "y").modal == review.modal
    assert File.exists?(Path.join(ctx.work, "notes-7"))
    assert {:noreply, shifted} = TUI.handle_event(%Mouse{kind: "scroll_down"}, review)
    assert shifted.modal.offset == 1
    assert press(shifted, "page_up").modal.offset == 0

    last = Enum.reduce(1..6, review, fn _, s -> press(s, "page_down") end)
    assert screen_at(last, %Frame{width: 30, height: 12}) =~ "notes-1"
    busy = put_in(last.conversation.busy?, true)
    assert press(busy, "y").modal.notice =~ "Wait"
    changed = press(%{last | id: "another-session"}, "y")
    assert changed.modal == nil
    assert screen(changed) =~ "Session changed"
    assert File.exists?(Path.join(ctx.work, "notes-7"))

    applying = press(last, "y")
    assert applying.modal.phase == :committing
    assert press(applying, "esc").modal == applying.modal
    assert result(applying).modal == nil
    for n <- 1..7, do: refute(File.exists?(Path.join(ctx.work, "notes-#{n}")))
  end

  test "no force option is offered and host policy sees the chosen count", ctx do
    edit(ctx, "one", "one")
    edit(ctx, "two", "two")

    policy = fn
      {:rewind, 2, false} -> {:deny, "Only one turn allowed"}
      _ -> :allow
    end

    picker = start(ctx, "/rewind", command_policy: policy) |> result()
    denied = picker |> press("right") |> press("enter")
    assert screen(denied) =~ "Only one turn allowed"
    refute screen(denied) =~ "--force"
    assert File.exists?(Path.join(ctx.work, "two"))
    assert File.exists?(Path.join(ctx.work, "one"))
  end

  test "cancelling the worker cannot reopen the picker, and empty histories are explained", ctx do
    waiting = start(ctx, "/undo")
    closed = waiting |> press("esc") |> result()
    assert closed.lines == []
    assert closed.modal == nil
    assert screen(start(ctx, "/undo") |> result()) =~ "nothing to undo"
    assert screen(start(ctx, "/redo") |> result()) =~ "nothing to redo"
  end
end
