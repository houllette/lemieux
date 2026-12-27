defmodule Lemieux.TUI.MCPModalTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.Paste
  alias Lemieux.TUI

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

    # Stale reply from another session is ignored.
    stale = {:mcp_ui_result, other_session, make_ref(), {:mcp_remove, "default"}, :ok, [], []}
    assert {:noreply, ignored} = TUI.handle_info(stale, state)
    assert ignored.tools.mcp_flow == state.tools.mcp_flow

    # Same-session late reply succeeds cleanly without KeyError.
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
    refute state.tools.mcp_flow.busy?
    assert System.get_env(env_name) == nil
    refute File.exists?(path)
  end
end
