defmodule Lemieux.TUI.MCPNavigationTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport
  alias ExRatatui.Event.{Mouse, Resize}
  alias ExRatatui.Frame
  alias Lemieux.TUI

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    statuses =
      for n <- 101..140,
          do: %{
            name: "server-#{n}",
            tool_count: 3,
            transport: "stdio",
            enabled?: true,
            error: nil
          }

    session = fake_session(snapshot("01MCP"), mcp_statuses: statuses)
    opts = [session: session, mcp_config: Path.join(dir, ".mcp.json")]
    %{session: session, opts: opts, state: opts |> tui() |> sized() |> command("/mcp")}
  end

  defp resize(state, w, h) do
    assert {:noreply, next} = TUI.handle_event(%Resize{width: w, height: h}, state)
    next
  end

  defp click(state, label) do
    frame = %Frame{width: state.terminal.width, height: state.terminal.height}
    cell = label_cell(painted_cells(state, frame), label)

    assert {:noreply, next} =
             TUI.handle_event(
               %Mouse{kind: "down", button: "left", x: cell.col, y: cell.row},
               state
             )

    next
  end

  test "server clicks and pages use the displayed rows, and moving cancels a pending decision", %{
    state: state
  } do
    state = resize(state, 48, 16) |> click("server-103")
    assert state.tools.mcp_flow.selected == 2
    assert screen_at(state, %Frame{width: 48, height: 16}) =~ "MCP servers · 3/40"
    pending = press(state, "d")
    assert screen_at(pending, %Frame{width: 48, height: 16}) =~ "Press d again"
    changed = press(pending, "page_down")
    assert changed.tools.mcp_flow.selected > 3
    refute screen(changed) =~ "Press d again"
    assert changed.tools.mcp_flow.confirm_remove == nil

    assert screen_at(changed, %Frame{width: 48, height: 16}) =~
             "› server-#{101 + changed.tools.mcp_flow.selected}"

    refute_received {:removed_mcp, _}
  end

  test "no hidden action fires after resize and a changed delete path needs a fresh review", %{
    state: state,
    tmp_dir: dir
  } do
    pending = press(state, "D")
    tiny = resize(pending, 16, 5)

    for code <- ["D", "d", "o", "r", "enter"] do
      after_key = press(tiny, code)
      refute after_key.tools.mcp_flow.busy?
      assert after_key.tools.mcp_flow.mode == :list
    end

    other = Path.join(dir, "changed.json")
    changed = press(put_in(pending.references.mcp_config, other), "D")
    refute changed.tools.mcp_flow.busy?
    assert changed.tools.mcp_flow.notice =~ other
    refute_received {:removed_mcp, _}
  end

  test "the complete deletion path must be reached before confirmation is available", %{
    state: state
  } do
    long = "/workspace/" <> String.duplicate("sub/", 45) <> "target.json"

    pending =
      state
      |> put_in([Access.key!(:references), :mcp_config], long)
      |> resize(32, 12)
      |> press("D")

    refute press(pending, "D").tools.mcp_flow.busy?
    last = Enum.reduce(1..8, pending, fn _, s -> press(s, "page_down") end)
    assert screen_at(last, %Frame{width: 32, height: 12}) =~ "target.json"
    assert press(last, "D").tools.mcp_flow.busy?
    assert_receive {:mcp_ui_result, _, _, {:mcp_delete, ^long, _}, {:error, _}, _, _}
  end

  test "a removal review accepts only the displayed decision or navigation", %{state: state} do
    for {key, hidden} <- [{"d", "D"}, {"D", "d"}] do
      pending = press(state, key)
      flow = pending.tools.mcp_flow

      for code <- ["o", "r", "a", "enter", hidden] do
        assert press(pending, code).tools.mcp_flow == flow
      end

      assert press(pending, "esc").tools.mcp_flow.notice == nil
    end

    tiny = resize(state, 16, 5)
    assert press(tiny, "a").tools.mcp_flow.mode == :list
    refute_received {:mcp_enabled, _, _}
    refute_received {:reconnected_mcp, _}
  end

  test "long notices have one pair of page controls and scrolling keeps the server", %{
    state: state
  } do
    frame = %Frame{width: 48, height: 16}

    message =
      "Loaded 1 server for this session · 1 connection error\n" <>
        String.duplicate("Details of the connection problem\n", 14) <> "Try reconnecting."

    first = state |> resize(48, 16) |> put_in([Access.key!(:tools), :mcp_flow, :notice], message)
    text = screen_at(first, frame)
    assert text =~ "MCP servers · 1/40"
    assert text =~ "connection error"
    assert length(:binary.matches(text, "[PgDn]")) == 1
    refute text =~ "[d Remove]"
    assert press(first, "d").tools.mcp_flow.confirm_remove == nil

    second = click(first, "[PgDn]")
    assert second.tools.mcp_flow.notice_offset > 0
    assert click(second, "[PgUp]").tools.mcp_flow.notice_offset == 0
    assert {:noreply, scrolled} = TUI.handle_event(%Mouse{kind: "scroll_down", x: 7, y: 9}, first)
    assert scrolled.tools.mcp_flow.selected == first.tools.mcp_flow.selected
    assert scrolled.tools.mcp_flow.notice_offset == second.tools.mcp_flow.notice_offset

    last = Enum.reduce(1..4, second, fn _, current -> click(current, "[PgDn]") end)
    assert screen_at(last, frame) =~ "Try reconnecting."
    assert screen_at(last, frame) =~ "[d Remove]"
    assert click(last, "[PgUp]").tools.mcp_flow.notice_offset < last.tools.mcp_flow.notice_offset
  end

  test "inspection follows the configured submit key and ignores an earlier opening of the same server",
       %{opts: opts, session: session} do
    state =
      tui(opts ++ [keys: %{"enter" => "newline", "f2" => "submit"}, clock: fn -> 0 end])
      |> sized()
      |> type("/mcp")
      |> press("f2")

    assert press(state, "enter").tools.mcp_flow.mode == :list
    assert screen_at(state, %Frame{width: 80, height: 24}) =~ "f2 Tools"
    tools = press(state, "f2")
    assert_receive {:mcp_inspection, ^session, "server-101", _, _} = stale
    fresh = tools |> press("esc") |> click("f2 Tools")
    assert_receive {:mcp_inspection, ^session, "server-101", _, _} = reply
    assert {:noreply, ^fresh} = TUI.handle_info(stale, fresh)
    assert {:noreply, shown} = TUI.handle_info(reply, fresh)
    assert screen(shown) =~ "Inspection unavailable"
  end
end
