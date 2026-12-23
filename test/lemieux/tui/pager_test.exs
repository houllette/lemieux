defmodule Lemieux.TUI.PagerTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.TUI.Pager

  test "the pager scrolls wrapped rows, resets between results and ignores pasted input" do
    opened =
      tui()
      |> Pager.remember("1", "read", "old")
      |> Pager.remember(
        "2",
        "bash",
        String.duplicate("line\n", 40) <> String.duplicate("x", 4000)
      )
      |> press("o", ["ctrl"])

    assert opened.modal == %{kind: :pager, index: 0, offset: 0}
    assert {:noreply, ^opened} = Pager.paste(%{text: "q"}, opened)
    assert press(opened, "z").modal == opened.modal
    assert press(opened, "j").modal.offset == 1
    assert press(opened, "k").modal.offset == 0

    page = press(opened, "page_down")
    assert page.modal.offset > 1
    assert press(page, "page_up").modal.offset == 0

    bottom = press(page, "end")
    assert bottom.modal.offset > 40
    assert press(bottom, "down").modal == bottom.modal
    assert press(bottom, "home").modal.offset == 0

    older = press(bottom, "left")
    assert %{index: 1, offset: 0} = older.modal
    assert screen(older) =~ "old"
    assert press(older, "left").modal == older.modal
    assert press(older, "right").modal == opened.modal
    assert press(older, "q").modal == nil
  end

  test "results replace the same call, evict older calls and cut large UTF-8 text cleanly" do
    state =
      Enum.reduce(1..21, tui(), fn id, state ->
        Pager.remember(state, to_string(id), "read", "content")
      end)

    state = Pager.remember(state, "12", "read", String.duplicate("🔬", 500_001))
    assert [%{id: "12", text: output} | rest] = state.session_view.outputs
    assert String.valid?(output)
    assert String.ends_with?(output, "… cut for the pager")
    assert Enum.map(rest, & &1.id) == Enum.map(21..2//-1, &to_string/1) -- ["12"]
    assert Pager.remember(state, "new", "write", nil) == state
  end
end
