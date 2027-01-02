defmodule Lemieux.TUI.ToolsPanelTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport
  alias ExRatatui.Event.Mouse
  alias ExRatatui.Widgets.Paragraph
  alias Lemieux.Providers.Scripted
  alias Lemieux.{Session, Tool, Tools, TUI}
  alias Lemieux.TUI.{Screen, Theme, ToolsPanel}
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir

  setup ctx do
    {session, provider} =
      SessionFixtures.start_session(SessionFixtures.runtime(ctx), [Scripted.complete("Done")],
        tools: [Tools.Read, Tools.Write, Tools.Eval],
        tool_profile: %{"shared" => true, "allow" => "all", "human_channel" => true}
      )

    state = tui(session: session, id: Session.id(session), lines: [{:model, "Earlier answer"}])
    %{session: session, state: state, provider: provider}
  end

  defp loaded(state) do
    %{session: session, token: token} = state.modal
    assert_receive {:tools_panel_result, ^session, ^token, _result} = reply
    assert {:noreply, state} = TUI.handle_info(reply, state)
    state
  end

  test "/tools opens a compact tray without chat echoes or a model request", ctx do
    before = ctx.state.lines
    entries = Session.snapshot(ctx.session).entries
    state = ctx.state |> command("/tools") |> loaded()
    assert state.modal.kind == :tools
    assert state.lines == before
    rendered = screen(state)
    assert rendered =~ "read · ✓ Active"
    assert rendered =~ "elixir · ⊘ Unavailable"
    assert typed(state) == ""
    assert Session.snapshot(ctx.session).entries == entries
    assert Scripted.requests(ctx.provider) == []

    for {width, height} <- [{120, 45}, {80, 24}, {25, 12}, {10, 5}] do
      state = %{state | terminal: %{state.terminal | width: width, height: height}}
      panes = Screen.panes(state)

      for {_widget, rect} <- ToolsPanel.render(state, panes) do
        assert rect.y >= panes.transcript.y
        bottom = if height >= 24, do: panes.input.y, else: panes.input.y + panes.input.height
        assert rect.y + rect.height <= bottom
        assert rect.x + rect.width <= width
      end
    end
  end

  test "the focused tool survives a resize and a hidden target can never be toggled", ctx do
    tools = ctx.state |> command("/tools") |> loaded() |> type("read")

    for {width, height} <- [{80, 16}, {48, 16}, {32, 12}] do
      assert {:noreply, sized} =
               TUI.handle_event(%ExRatatui.Event.Resize{width: width, height: height}, tools)

      cells = painted_cells(sized, %ExRatatui.Frame{width: width, height: height})
      text = Enum.map_join(cells, & &1.symbol)
      assert text =~ "› read · ✓ Active"
      assert text =~ "Deactivate"
    end

    for {width, height} <- [{12, 16}, {48, 5}] do
      assert {:noreply, tiny} =
               TUI.handle_event(%ExRatatui.Event.Resize{width: width, height: height}, tools)

      refute screen_at(tiny, %ExRatatui.Frame{width: width, height: height}) =~ "Deactivate"
      assert press(tiny, "enter").modal.token == nil
      assert press(tiny, " ").modal.token == nil
    end

    assert Enum.find(Session.tool_status(ctx.session), &(&1.name == "read")).enabled?
  end

  test "page keys use the actual list height and a long name is never selected invisibly" do
    statuses = for n <- 10..70, do: %{name: "host__tool_#{n}", source: :local, enabled?: true}
    session = fake_session(snapshot("01TOOLS"), tool_statuses: statuses)
    state = tui(session: session) |> command("/tools") |> loaded()
    {:noreply, sized} = TUI.handle_event(%ExRatatui.Event.Resize{width: 48, height: 16}, state)

    count =
      length(
        Regex.scan(~r/host__tool_\d+/, screen_at(sized, %ExRatatui.Frame{width: 48, height: 16}))
      )

    assert count > 0
    assert press(sized, "page_down").modal.selected == "host__tool_#{10 + count}"
    {:noreply, narrow} = TUI.handle_event(%ExRatatui.Event.Resize{width: 15, height: 24}, state)
    assert press(narrow, "enter").modal.token == nil
    refute_received {:set_tool_access, _, _}
  end

  test "short descriptions open a scrollable detail with no implicit tool change" do
    long = "Inspect staged files without publishing. " <> String.duplicate("More detail. ", 95)

    tool = %{
      name: "inspect",
      source: {:mcp, "sample"},
      enabled?: true,
      description: long <> "Last sentence."
    }

    session = fake_session(snapshot("01DETAILS"), tool_statuses: [tool])
    tools = tui(session: session) |> command("/tools") |> loaded() |> type("insp")
    frame = %ExRatatui.Frame{width: 48, height: 16}
    {:noreply, tools} = TUI.handle_event(%ExRatatui.Event.Resize{width: 48, height: 16}, tools)
    text = screen_at(tools, frame)
    assert text =~ "Inspect staged files without publishing."
    assert text =~ "→ Details"
    assert text =~ "Session permissions still apply."
    detail = press(tools, "right")
    assert screen_at(detail, frame) =~ "MCP sample"
    refute screen_at(detail, frame) =~ "Deactivate"
    assert press(detail, " ").modal == detail.modal
    last = press(detail, "end")
    assert screen_at(last, frame) =~ "Last sentence."
    assert press(last, "left").modal == tools.modal
    assert press(last, "enter").modal == tools.modal
    refute_received {:set_tool_access, _, _}
  end

  test "the click target ends at the visible button and uses the Wizard submit binding", ctx do
    tools =
      tui(session: ctx.session, keys: %{"f2" => "submit", "enter" => "newline"})
      |> type("/tools")
      |> press("f2")
      |> loaded()
      |> type("read")

    assert screen(tools) =~ "[f2 Deactivate]"
    assert press(tools, "enter").modal == tools.modal

    {%Paragraph{}, rect} =
      Enum.find(ToolsPanel.render(tools, Screen.panes(tools)), fn
        {%Paragraph{text: "[f2 Deactivate]"}, _} -> true
        _ -> false
      end)

    outside = %Mouse{kind: "down", button: "left", x: rect.x + 18, y: rect.y}
    assert {:noreply, same} = TUI.handle_event(outside, tools)
    assert same.modal == tools.modal
    changed = press(same, "f2") |> loaded()
    assert screen(changed) =~ "[f2 Activate]"
    refute Enum.find(Session.tool_status(ctx.session), &(&1.name == "read")).enabled?
  end

  test "a refresh that removes the selection waits for another explicit choice", ctx do
    tools = ctx.state |> command("/tools") |> loaded() |> press("end")
    refresh = ToolsPanel.refresh(tools)
    assert_receive {:tools_panel_result, _, token, {:ok, statuses}}
    remaining = Enum.reject(statuses, &(&1.name == tools.modal.selected))
    lost = ToolsPanel.answer(refresh, ctx.session, token, {:ok, remaining})
    assert is_nil(lost.modal.selected)
    assert screen(lost) =~ "Choose another tool"
    assert press(lost, "enter").modal == lost.modal
    assert press(lost, "down").modal.selected == hd(lost.modal.rows).name
  end

  test "paste filters tools, refreshing holds the selection and control-C closes the tray", ctx do
    state = ctx.state |> command("/tools") |> loaded()
    assert {:noreply, filtered} = TUI.handle_event(%ExRatatui.Event.Paste{content: "read"}, state)
    assert filtered.modal.selected == "read"
    refreshing = press(filtered, "r", ["ctrl"])
    assert is_reference(refreshing.modal.token)
    assert screen(refreshing) =~ "Updating…"
    assert ToolsPanel.refresh(refreshing) == refreshing
    assert press(refreshing, "enter").modal == refreshing.modal
    ready = loaded(refreshing)
    assert ready.modal.token == nil
    refute screen(ready) =~ "Updating…"
    assert ready.modal.query == "read"
    assert ready.modal.selected == "read"
    assert press(ready, "c", ["ctrl"]).modal == nil
    assert Enum.find(Session.tool_status(ctx.session), &(&1.name == "read")).enabled?
  end

  test "tool status errors release the pending request without discarding the list", ctx do
    state = ctx.state |> command("/tools") |> loaded()
    waiting = ToolsPanel.refresh(state)
    assert screen(waiting) =~ "Updating…"
    %{session: session, token: token} = waiting.modal
    assert_receive {:tools_panel_result, ^session, ^token, {:ok, _}}

    for {reason, message} <- [
          {:busy, "Wait for the current turn"},
          {:session_disconnected, "disconnected"},
          {:other, "Could not change tools"}
        ] do
      answered = ToolsPanel.answer(waiting, ctx.session, token, {:error, reason})
      assert answered.modal.notice =~ message
      assert answered.modal.token == nil
      assert answered.modal.rows == state.modal.rows
      assert screen(answered) =~ "[Toggle unavailable]"
    end
  end

  test "wheel selection stops at either end of the list", ctx do
    state = ctx.state |> command("/tools") |> loaded() |> press("home")
    assert {:noreply, down} = ToolsPanel.mouse(%Mouse{kind: "scroll_down", x: 0, y: 0}, state)
    assert down.modal.selected == List.last(state.modal.rows).name
    assert {:noreply, up} = ToolsPanel.mouse(%Mouse{kind: "scroll_up", x: 0, y: 0}, down)
    assert up.modal.selected == hd(state.modal.rows).name
  end

  test "keyboard and mouse toggle both ways and update the next request without chat receipts",
       ctx do
    state = ctx.state |> command("/tools") |> loaded() |> type("read")
    assert state.modal.selected == "read"
    state = state |> press(" ") |> loaded()
    refute Enum.find(Session.tool_status(ctx.session), &(&1.name == "read")).enabled?
    assert screen(state) =~ "Inactive"
    assert state.lines == ctx.state.lines
    assert_receive {:lemieux, _, {:tool_access_changed, :disabled, ["read"], _} = event}
    state = info(state, event)
    assert state.lines == ctx.state.lines

    {%Paragraph{text: "[Enter Activate]"}, rect} =
      Enum.find(ToolsPanel.render(state, Screen.panes(state)), fn
        {%Paragraph{text: "[Enter Activate]"}, _} -> true
        _ -> false
      end)

    assert {:noreply, state} =
             TUI.handle_event(%Mouse{kind: "down", button: "left", x: rect.x, y: rect.y}, state)

    state = loaded(state)
    assert Enum.find(Session.tool_status(ctx.session), &(&1.name == "read")).enabled?
    assert state.lines == ctx.state.lines
    assert_receive {:lemieux, _, {:tool_access_changed, :enabled, ["read"], _} = event}
    state = info(state, event)
    assert state.lines == ctx.state.lines
    state = state |> press("enter") |> loaded() |> press("esc")
    assert state.modal == nil
    :ok = Session.prompt(ctx.session, "Answer")
    assert_receive {:lemieux, _, {:finished, :stop}}
    assert [request] = Scripted.requests(ctx.provider)
    refute Enum.any?(request.tools, &(Tool.name(&1) == "read"))
  end

  test "host restrictions and command policy cannot be toggled around", ctx do
    state = ctx.state |> command("/tools") |> loaded() |> type("elixir") |> press("enter")
    assert screen(state) =~ "host profile"
    refute Enum.find(Session.tool_status(ctx.session), &(&1.name == "elixir")).enabled?
    state = state |> press("esc")

    state =
      put_in(state.tool_choices.command_policy, fn
        {:disable_tools, _} -> {:deny, "Host locks tool changes"}
        _ -> :allow
      end)

    state = state |> command("/tools") |> loaded() |> type("write") |> press("enter")
    assert screen(state) =~ "Host locks tool changes"
    assert Enum.find(Session.tool_status(ctx.session), &(&1.name == "write")).enabled?
    assert state.lines == ctx.state.lines
  end

  test "a closed tray ignores late replies and preserves its composer draft", ctx do
    state = ctx.state |> type("draft") |> ToolsPanel.open()
    state = press(state, "esc")
    state = loaded_reply(state)
    assert state.modal == nil
    assert typed(state) == "draft"
    assert state.lines == ctx.state.lines
  end

  defp loaded_reply(state) do
    assert_receive {:tools_panel_result, _, _, _} = reply
    assert {:noreply, state} = TUI.handle_info(reply, state)
    state
  end

  test "native cells distinguish active inactive and restricted tools in each theme", ctx do
    assert {:ok, ["write"]} = Session.disable_tools(ctx.session, ["write"])
    state = ctx.state |> command("/tools") |> loaded()

    for theme <- [Theme.dark(), Theme.light(), Theme.mono()] do
      state = put_in(state.appearance.theme, theme)
      text = Enum.map_join(painted_cells(state), & &1.symbol)
      assert text =~ "Earlier answer"
      assert text =~ "✓ Active"
      assert text =~ "○ Inactive"
      assert text =~ "⊘ Unavailable"
      lines = screen(state)
      assert lines =~ "Filter:"

      spans =
        ToolsPanel.render(state, Screen.panes(state))
        |> Enum.flat_map(fn
          {%Paragraph{text: lines}, _} when is_list(lines) -> Enum.flat_map(lines, & &1.spans)
          _ -> []
        end)

      assert Enum.any?(spans, &(:bold in &1.style.modifiers))

      unless theme.name == "mono" do
        assert length(Enum.uniq_by(spans, & &1.style.fg)) >= 4
      end
    end
  end

  test "the tray filters MCP tools, scrolls long lists and handles empty matches" do
    statuses =
      for n <- 1..80,
          do: %{
            name: "fixture__tool_#{String.pad_leading(to_string(n), 2, "0")}",
            source: {:mcp, "fixture"},
            enabled?: rem(n, 2) == 0
          }

    session = fake_session(snapshot("01TOOLS"), tool_statuses: statuses)
    state = tui(session: session) |> command("/tools") |> loaded()
    state = state |> press("end")
    assert state.modal.selected == "fixture__tool_80"
    assert screen(state) =~ "fixture__tool_80"
    state = state |> type("fixture__tool_02")
    assert length(state.modal.rows) == 1
    assert screen(state) =~ "MCP fixture"
    state = state |> type("missing")
    assert state.modal.rows == []
    assert screen(state) =~ "No matching tools"
    assert press(state, "enter").modal.token == nil
    state = press(state, "backspace")
    assert String.ends_with?(state.modal.query, "missin")
    refute_received {:prompted, _}
  end

  test "busy and denied inspection stay out of the transcript", ctx do
    state = ctx.state
    state = put_in(state.conversation.busy?, true)
    state = state |> command("/tools") |> loaded() |> type("read") |> press("enter")
    assert screen(state) =~ "Wait for the current turn"
    assert state.modal.token == nil
    assert state.lines == ctx.state.lines
    state = state |> press("esc")

    state =
      put_in(state.tool_choices.command_policy, fn
        :tools_status -> {:deny, "Catalog hidden"}
        _ -> :allow
      end)

    state = command(state, "/tools")
    assert state.modal == nil
    assert state.terminal.feedback.text == "Catalog hidden"
    assert state.lines == ctx.state.lines
  end
end
