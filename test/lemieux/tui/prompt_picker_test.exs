defmodule Lemieux.TUI.PromptPickerTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.{Mouse, Paste}
  alias ExRatatui.Frame
  alias Lemieux.Conversation.Command.Prompts
  alias Lemieux.Providers.Scripted
  alias Lemieux.{Session, TUI}
  alias Lemieux.TUI.{Modal, Screen}
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @fixture Path.expand("../../fixtures/mcp_server.py", __DIR__)

  setup context do
    servers =
      for name <- Map.get(context, :servers, []) do
        flags = if name == "down", do: ["--fail-prompts"], else: []
        %{"name" => name, "command" => "python3", "args" => [@fixture, "duplex" | flags]}
      end

    {session, provider} =
      SessionFixtures.start_session(
        SessionFixtures.runtime(context),
        [Scripted.complete("Reviewed")],
        tools: [],
        mcp_servers: servers
      )

    assert length(Session.mcp_status(session, :infinity)) == length(servers)
    state = tui(session: session, id: Session.id(session), lines: [{:model, "Previous answer"}])
    %{session: session, state: sized(state), provider: provider}
  end

  defp open(state) do
    state = command(state, "/prompts")
    assert %{kind: :inspector, token: token, loading: _} = state.modal
    assert screen(state) =~ "Loading"
    session = state.session
    assert_receive {:prompt_picker_result, ^session, ^token, result}
    {state, result}
  end

  defp loaded(%{modal: %{token: token}} = state, result) do
    assert {:noreply, state} =
             TUI.handle_info({:prompt_picker_result, state.session, token, result}, state)

    state
  end

  @tag servers: ["docs", "down"]
  test "a working server survives a failed listing and Enter only drafts the command", ctx do
    {state, result} = open(ctx.state)
    state = loaded(state, result)
    assert state.lines == ctx.state.lines
    assert screen(state) =~ "/mcp__docs__review"
    assert screen(state) =~ "Asks for a review of a file."
    assert screen(state) =~ "Required  path"
    assert typed(state) == ""
    state = press(state, "enter")
    assert is_nil(state.modal)
    assert typed(state) == "/mcp__docs__review "
    assert Scripted.requests(ctx.provider) == []
    refute Enum.any?(Session.snapshot(ctx.session).entries, &(&1.type == :user))

    state = command(state, ~s(path="my file.ex"))
    assert_receive {:mcp_prompt_result, "mcp__docs__review", {:ok, text}} = reply
    assert text =~ "Please review my file.ex"
    assert {:noreply, _state} = TUI.handle_info(reply, state)
    assert_receive {:lemieux, _, {:finished, :stop}}
    assert [request] = Scripted.requests(ctx.provider)
    assert Enum.any?(request.entries, &(&1.type == :user and &1.payload["text"] == text))
  end

  test "long menus scroll, filter and keep descriptions and argument labels on their own lines",
       ctx do
    {state, _empty} = open(ctx.state)
    prompts = for i <- 101..140, do: prompt(i)
    state = loaded(state, {:ok, prompts})
    assert screen(state) =~ "Required  path"
    assert screen(state) =~ "Optional  language"
    assert screen(state) =~ "Check 101 safely"
    refute screen(state) =~ "\e"
    refute screen(state) =~ "Check 140"

    paged = press(state, "page_down")
    assert paged.modal.index > 1
    next = press(paged, "down")
    assert next.modal.index == paged.modal.index + 1
    moved = press(next, "up")
    assert moved.modal.index == paged.modal.index
    assert screen(moved) =~ "› /mcp__docs__item#{101 + moved.modal.index}"
    assert press(moved, "page_up").modal.index == 0
    last = press(moved, "end")
    assert screen(last) =~ "› /mcp__docs__item140"
    refute screen(last) =~ "Check 101"
    assert press(last, "home").modal.index == 0

    filtered = type(last, "NONE")
    assert screen(filtered) =~ "No matches"
    assert press(filtered, "enter").modal
    assert typed(filtered) == ""
    filtered = Enum.reduce(1..4, filtered, fn _, s -> press(s, "backspace") end)
    assert {:noreply, state} = TUI.handle_event(%Paste{content: "CHECK 123"}, filtered)
    assert screen_at(state, %Frame{width: 80, height: 24}) =~ "1/1"
    assert typed(press(state, "enter")) == "/mcp__docs__item123 "
    assert Scripted.requests(ctx.provider) == []
  end

  test "Escape during loading discards old replies, including ones for another session", ctx do
    {loading, _} = open(%{ctx.state | clock: fn -> 0 end})
    token = loading.modal.token
    state = press(loading, "esc")
    assert is_nil(state.modal)
    {fresh, _} = open(state)
    stale = {:prompt_picker_result, ctx.session, token, {:ok, [prompt(1)]}}
    assert {:noreply, ^fresh} = TUI.handle_info(stale, fresh)
    wrong_session = {:prompt_picker_result, self(), fresh.modal.token, {:ok, [prompt(2)]}}
    assert {:noreply, ^fresh} = TUI.handle_info(wrong_session, fresh)
    state = fresh |> loaded({:ok, [prompt(3)]}) |> press("esc")
    assert is_nil(state.modal)
    assert typed(state) == ""
    assert state.lines == ctx.state.lines
  end

  test "the selected command stays in bounds in a small terminal", ctx do
    {state, _} = open(ctx.state)
    state = loaded(state, {:ok, for(i <- 1..23, do: prompt(i))}) |> press("end")

    for {width, height} <- [{46, 13}, {25, 10}, {12, 5}] do
      state = %{state | terminal: %{state.terminal | width: width, height: height}}
      panes = Screen.panes(state)
      widgets = Modal.render(state, panes)

      for {_, body} <- widgets do
        assert body.x + body.width <= width
        assert body.y + body.height <= height
      end

      if width >= 25 do
        assert screen_at(state, %Frame{width: width, height: height}) =~ "item23"
      else
        assert press(state, "enter").modal
        assert typed(state) == ""
      end
    end
  end

  test "a click selects the painted prompt and filling never sends it", ctx do
    {state, _} = open(ctx.state)
    state = loaded(state, {:ok, for(i <- 1..34, do: prompt(i))})
    frame = %Frame{width: 80, height: 24}
    cell = label_cell(painted_cells(state, frame), "item3")
    click = %Mouse{kind: "down", button: "left", x: cell.col, y: cell.row}
    assert {:noreply, state} = TUI.handle_event(click, state)
    assert screen_at(state, frame) =~ "Check 3 safely"
    assert {:noreply, state} = TUI.handle_event(%{click | kind: "scroll_down"}, state)
    assert screen_at(state, frame) =~ "Check 6 safely"
    assert typed(state) == ""
    assert typed(press(state, "enter")) == "/mcp__docs__item6 "
    assert Scripted.requests(ctx.provider) == []
  end

  test "no prompt servers leaves a clear message and no selection", ctx do
    {state, result} = open(ctx.state)
    assert result == {:ok, []}
    state = loaded(state, result)
    assert screen(state) =~ "No connected MCP server offers prompts"
    assert typed(press(state, "enter")) == ""
    assert is_nil(press(state, "esc").modal)
  end

  @tag servers: ["down"]
  test "a failed listing is different from an empty one", ctx do
    {state, result} = open(ctx.state)
    assert {:error, reason} = result
    assert reason =~ "down"
    assert screen(loaded(state, result)) =~ "Could not list MCP prompts"
  end

  test "a missing session and a denied command do not launch the picker", ctx do
    state = command(%{ctx.state | session: nil}, "/prompts")
    assert is_nil(state.modal)
    assert screen(state) =~ "no session"
    state = ctx.state

    state =
      put_in(state.tool_choices.command_policy, fn
        :mcp_prompts -> {:deny, "Prompts disabled"}
        _ -> :allow
      end)

    state = command(state, "/prompts")
    assert is_nil(state.modal)
    assert screen(state) =~ "Prompts disabled"
  end

  test "a session lost during lookup returns an actionable failure", ctx do
    GenServer.stop(ctx.session)
    assert {:error, reason} = Prompts.list(ctx.session)
    assert reason =~ "session"
  end

  defp prompt(i) do
    %{
      name: "item#{i}",
      server: "docs",
      command: "mcp__docs__item#{i}",
      description: "Check \e[32m#{i}\e[0m\nsafely",
      arguments: [%{"name" => "path", "required" => true}, %{"name" => "language"}]
    }
  end
end
