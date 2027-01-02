defmodule Lemieux.TUI.MCPModalTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.{Mouse, Paste}
  alias Lemieux.TUI

  defp add_form do
    tui(session: fake_session(snapshot("01ADD"))) |> command("/mcp") |> press("a")
  end

  test "Left edits the active field and Tab carries the latest edit to the server descriptor" do
    state = add_form() |> type("ac") |> press("left") |> type("b")
    assert typed(state) == "abc"
    review = state |> press("enter") |> press("enter") |> type("https://example.test")
    review = review |> press("enter") |> press("enter") |> press("enter")
    edit = review |> press("down") |> press("enter") |> type("-new") |> press("back_tab")
    assert screen(edit) =~ "abc-new"
    assert TUI.MCPForm.server(edit.tools.mcp_flow.questionnaire)["name"] == "abc-new"
    assert press(edit, "esc").tools.mcp_flow.questionnaire == nil
  end

  test "a late save cannot close a newer form and an active failure leaves it editable" do
    review =
      add_form()
      |> type("demo")
      |> press("enter")
      |> press("enter")
      |> type("https://example.test")
      |> press("enter")
      |> press("enter")
      |> press("enter")

    assert review.tools.mcp_flow.questionnaire.review?
    token = make_ref()
    action = {:mcp_add, "test.json", "demo"}
    stale = {:mcp_ui_result, review.session, token, action, :ok, [], []}
    assert {:noreply, ignored} = TUI.handle_info(stale, review)
    assert ignored.tools.mcp_flow == review.tools.mcp_flow

    busy =
      put_in(
        review.tools.mcp_flow,
        Map.merge(review.tools.mcp_flow, %{pending_token: token, busy?: true, notice: "Working…"})
      )

    failed = {:mcp_ui_result, review.session, token, action, {:error, :server_disabled}, [], []}
    assert {:noreply, retry} = TUI.handle_info(failed, busy)
    refute retry.tools.mcp_flow.busy?
    assert screen(retry) =~ "off for this session"
    assert typed(retry |> press("down") |> press("enter")) == "demo"
  end

  test "a mouse click places the insertion point inside the name editor" do
    state = add_form() |> type("ac")

    rect =
      TUI.QuestionPanel.editor_area(state.tools.mcp_flow.questionnaire, TUI.Screen.panes(state))

    event = %Mouse{kind: "down", button: "left", x: rect.x + 1, y: rect.y}
    assert {:noreply, moved} = TUI.handle_event(event, state)
    assert typed(type(moved, "b")) == "abc"
  end

  test "switching transports discards inactive fields and their editor drafts" do
    http = add_form() |> type("demo") |> press("enter") |> press("enter")

    stdio =
      http |> type("https://example.test") |> press("back_tab") |> press("down") |> press("enter")

    flow = stdio.tools.mcp_flow.questionnaire
    refute Map.has_key?(flow.answers, "url")
    refute Map.has_key?(flow.other_drafts, "url")
    http = stdio |> press("back_tab") |> press("up") |> press("enter")
    assert typed(http) == ""
  end

  test "validation and progress stay visible even on a compact screen" do
    state = add_form()
    frame = %ExRatatui.Frame{width: 38, height: 12}
    state = put_in(state.terminal, %{state.terminal | width: 38, height: 12})
    assert screen_at(press(state, "enter"), frame) =~ "Enter a name"
    busy = state |> put_in([Access.key!(:tools), :mcp_flow, :busy?], true)
    busy = put_in(busy.tools.mcp_flow.notice, "Working…")
    assert screen_at(busy, frame) =~ "Working…"
    assert {:noreply, after_paste} = TUI.handle_event(%Paste{content: "later"}, busy)
    assert after_paste.tools.mcp_flow == busy.tools.mcp_flow
    assert typed(after_paste) == ""
  end

  test "the add-server form highlights validation feedback separately from its prompt" do
    session = fake_session(snapshot("01MCPNAME"))
    state = tui(session: session) |> command("/mcp") |> press("a") |> press("enter")
    cells = painted_cells(state)
    assert label_cell(cells, "Server name").fg == :yellow
    assert label_cell(cells, "Enter a name").fg == :light_red
  end

  test "/mcp accepts a late mcp_ui_result without KeyError and drops cross-session replies" do
    session =
      fake_session(snapshot("01MCPLATE"),
        mcp_statuses: [
          %{name: "default", transport: "http", tool_count: 1, enabled?: true, error: nil}
        ]
      )

    other_session = fake_session(snapshot("01MCPOTHER"))
    state = tui(session: session) |> command("/mcp")
    assert Map.has_key?(state.tools.mcp_flow, :confirm_delete)
    assert Map.has_key?(state.tools.mcp_flow, :questionnaire)

    stale = {:mcp_ui_result, other_session, make_ref(), {:mcp_remove, "default"}, :ok, [], []}
    assert {:noreply, ignored} = TUI.handle_info(stale, state)
    assert ignored.tools.mcp_flow == state.tools.mcp_flow

    late =
      {:mcp_ui_result, session, make_ref(), {:mcp_reconnect, "default"}, :ok,
       [%{name: "default", transport: "http", tool_count: 2, enabled?: true, error: nil}], []}

    assert {:noreply, updated} = TUI.handle_info(late, state)
    assert updated.tools.mcp_flow.notice =~ "connected with 2 tools"
    assert updated.tools.mcp_flow.confirm_delete == nil
  end

  @tag :tmp_dir
  test "a policy-denied MCP add does not leak secrets into System env", %{tmp_dir: cwd} do
    env_name = "DENIED_MCP_SECRET_TOKEN_#{System.unique_integer([:positive])}"
    on_exit(fn -> System.delete_env(env_name) end)
    session = fake_session(snapshot("01MCPDENY"))
    path = Path.join(cwd, ".mcp.json")

    policy = fn
      {:mcp_add, _path} -> {:deny, "adding MCP servers is disabled"}
      _other -> :allow
    end

    state =
      tui(session: session, cwd: cwd, mcp_config: path, command_policy: policy)
      |> command("/mcp")
      |> press("a")
      |> type("blocked")
      |> press("enter")
      |> press("down")
      |> press("enter")
      |> type("python3")
      |> press("enter")
      |> press("enter")

    assert {:noreply, state} =
             TUI.handle_event(
               %Paste{content: JSON.encode!(%{env_name => "super-secret"})},
               state
             )

    state = state |> press("enter") |> press("down") |> press("enter") |> press("enter")
    assert state.tools.mcp_flow.notice == "adding MCP servers is disabled"

    assert screen_at(state, %ExRatatui.Frame{width: 80, height: 24}) =~
             "adding MCP servers is disabled"

    refute screen(state) =~ "super-secret"
    refute state.tools.mcp_flow.busy?
    assert System.get_env(env_name) == nil
    refute File.exists?(path)
  end
end
