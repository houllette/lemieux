defmodule Lemieux.TUI.DraftSelectionTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.CellSession
  alias ExRatatui.Frame
  alias Lemieux.TUI
  alias Lemieux.TUI.Screen
  alias Lemieux.TUI.TaskPanel

  test "a composer drag highlights and replaces exactly the selected text without copying" do
    parent = self()

    state =
      tui(clipboard: fn text -> send(parent, {:copied, text}) end)
      |> sized()
      |> type("hello world")

    %{x: x, y: y} = Screen.panes(state).input
    selected = events(state, [{"down", x + 3, y + 1}, {"drag", x + 6, y + 1}])

    assert caret(selected) == {0, 5}
    cells = drawn_cells(selected)
    background = fn col -> Enum.find(cells, &(&1.row == y + 1 and &1.col == col)).bg end
    assert background.(x + 3) != background.(x + 2)
    assert background.(x + 3) == background.(x + 5)

    released = events(selected, [{"up", x + 6, y + 1}])
    assert released.selection == nil
    assert typed(type(released, "X")) == "heX world"
    refute_received {:copied, _text}
  end

  test "a drag can reverse across a soft wrap and end on a different cell on release" do
    state = tui() |> sized()
    state = put_in(state.terminal.width, 20)
    :ok = ExRatatui.textarea_insert_str(state.input, String.duplicate("a", 18) <> "0123456789")
    %{x: x, y: y} = Screen.panes(draw(state)).input

    selected =
      events(state, [
        {"down", x + 4, y + 2},
        {"drag", x + 8, y + 2},
        {"drag", x + 16, y + 1},
        {"up", x + 15, y + 1}
      ])

    assert typed(type(selected, "X")) == String.duplicate("a", 14) <> "X3456789"
  end

  test "a draft drag stays in the editor across pane boundaries and keeps graphemes intact" do
    state = tui(lines: said(100)) |> sized()
    :ok = ExRatatui.textarea_insert_str(state.input, "aé中\nlast")
    %{x: x, y: y} = Screen.panes(draw(state)).input

    selected =
      events(state, [
        {"down", x + 3, y + 2},
        {"drag", x + 2, 1},
        {"up", x + 2, 1}
      ])

    assert selected.selection == nil
    assert selected.scroll == 0
    assert typed(type(selected, "X")) == "aXst"
  end

  test "clicking at the moving end of a selection collapses it" do
    state = tui() |> sized() |> type("abcdef") |> press("left", ["shift"])
    %{x: x, y: y} = Screen.panes(state).input
    clicked = events(state, [{"down", x + 6, y + 1}, {"up", x + 6, y + 1}])
    assert typed(type(clicked, "X")) == "abcdeXf"
  end

  test "Shift+Up and Down extend and reverse selection across explicit draft lines" do
    draft = "first\nsecond\nthird"
    state = tui(history: ["older prompt"], lines: said(100)) |> sized()
    :ok = ExRatatui.textarea_insert_str(state.input, draft)
    state = draw(state)
    selected = press(state, "up", ["shift"])
    assert selected.modal == nil
    assert ExRatatui.textarea_cursor(selected.input) == {1, 5}
    assert typed(selected) == draft
    assert selected.scroll == 0
    reversed = press(selected, "down", ["shift"])
    assert ExRatatui.textarea_cursor(reversed.input) == {2, 5}
    assert typed(reversed) == draft

    selected = press(reversed, "up", ["shift"])
    assert typed(type(selected, "X")) == "first\nseconX"
    restored = selected |> press("z", ["ctrl"]) |> press("z", ["ctrl"])
    assert typed(restored) == draft

    boundary = Enum.reduce(1..8, restored, fn _, state -> press(state, "up", ["shift"]) end)
    assert boundary.modal == nil
    assert boundary.scroll == 0
    assert typed(boundary) == draft
  end

  test "soft-wrapped drafts select visual rows and still offer Tasks through F6" do
    draft = String.duplicate("x", 50)
    state = tui() |> sized()
    state = put_in(state.terminal.width, 20)
    :ok = ExRatatui.textarea_insert_str(state.input, draft)
    state = draw(state)
    selected = press(state, "up", ["shift"])
    assert selected.modal == nil
    assert ExRatatui.textarea_cursor(selected.input) == {0, 32}
    assert typed(type(selected, "Z")) == String.duplicate("x", 32) <> "Z"
    restored = selected |> press("z", ["ctrl"]) |> press("z", ["ctrl"])
    assert typed(restored) == draft

    label = Enum.map_join(TaskPanel.title(restored, 80), & &1.content)
    assert label =~ "F6"
    refute label =~ "Shift+Up"
    assert press(restored, "f6").modal.kind == :tasks
    assert press(tui() |> sized(), "up", ["shift"]).modal.kind == :tasks
  end

  test "explicit custom Shift+Up actions keep their meaning while unbound arrows select" do
    state = tui(keys: %{"shift-up" => "page_up"}, lines: said(100)) |> sized()
    :ok = ExRatatui.textarea_insert_str(state.input, "first\nsecond")
    assert press(state, "up", ["shift"]).scroll > 0

    state = tui(keys: %{"shift-up" => "forward", "f7" => "tasks"}) |> sized()
    :ok = ExRatatui.textarea_insert_str(state.input, "first\nsecond")
    selected = state |> draw() |> press("up", ["shift"])
    assert selected.modal == nil
    assert ExRatatui.textarea_cursor(selected.input) == {0, 5}
    assert press(selected, "f7").modal.kind == :tasks
  end

  defp draw(state) do
    drawn_cells(state)
    state
  end

  defp drawn_cells(state) do
    cells = CellSession.new(state.terminal.width, state.terminal.height)
    frame = %Frame{width: state.terminal.width, height: state.terminal.height}
    :ok = CellSession.draw(cells, TUI.render(state, frame))
    snapshot = CellSession.take_cells(cells)
    :ok = CellSession.close(cells)
    snapshot.cells
  end
end
