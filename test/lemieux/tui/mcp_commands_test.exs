defmodule Lemieux.TUI.MCPCommandsTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport

  alias Lemieux.Feedback.Dialogue
  alias Lemieux.MCP.Config, as: MCPConfig
  alias Lemieux.TUI
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir

  defmodule Custom do
    @behaviour Lemieux.Conversation.Command
    @impl true
    def spec, do: %{name: "mcp", description: "custom", action: :custom, accepts_arguments?: true}
    @impl true
    def parse(arguments, _conversation), do: [{:say, "custom #{arguments}"}]
    @impl true
    def perform(acc, _host, _effect), do: acc
  end

  setup %{tmp_dir: cwd} do
    session = fake_session(snapshot("01MCP"))
    path = Path.join(cwd, ".mcp.json")
    state = tui(session: session, cwd: cwd, mcp_config: path)
    %{state: state, path: path, session: session}
  end

  defp scope(state) do
    state
    |> command("/mcp")
    |> press("a")
    |> type("demo")
    |> press("enter")
    |> press("enter")
    |> type("https://example.test")
    |> press("enter")
    |> press("enter")
  end

  defp result(state) do
    assert %{busy?: true, pending_token: token} = state.tools.mcp_flow
    session = state.session
    assert_receive {:mcp_ui_result, ^session, ^token, _, _, _, _} = reply
    assert {:noreply, done} = TUI.handle_info(reply, state)
    refute done.tools.mcp_flow.busy?
    done
  end

  test "no settings file means a session-only default, never an implicit repository write", ctx do
    choosing = scope(ctx.state)
    assert screen(choosing) =~ "This session"
    assert screen(choosing) =~ "Personal settings unavailable"
    refute screen(choosing) =~ "My settings"
    review = press(choosing, "enter")
    assert screen(review) =~ "Connect once"
    assert screen(review) =~ "no file"
    done = review |> press("enter") |> result()
    assert_receive {:added_mcp, [%{"name" => "demo"}]}
    assert done.tools.mcp_flow.notice =~ "this session"
    refute done.tools.mcp_flow.notice =~ "Saved"
    refute File.exists?(ctx.path)
  end

  test "personal storage is reviewed at the real path and cannot fall back to a project file",
       ctx do
    personal = Path.join(ctx.tmp_dir, "private.json")

    review =
      ctx.state
      |> put_in([Access.key!(:references), :config_path], personal)
      |> scope()
      |> press("enter")

    assert screen(review) =~ "My settings"
    assert TUI.MCPForm.summary(review.tools.mcp_flow.questionnaire, %{id: "scope"}) =~ personal
    assert screen(review) =~ "private.json"

    changed = put_in(review.references.config_path, nil) |> press("enter")
    assert changed.tools.mcp_flow.notice =~ "destination changed"
    refute changed.tools.mcp_flow.busy?
    refute File.exists?(ctx.path)
    refute File.exists?(personal)
    refute_received {:added_mcp, _}

    done = review |> press("enter") |> result()
    assert done.tools.mcp_flow.notice =~ personal
    assert %{"mcp_servers" => %{"demo" => _}} = personal |> File.read!() |> JSON.decode!()
    refute File.exists?(ctx.path)
  end

  test "the review keeps the destination filename readable as the path and width change", ctx do
    for n <- [1, 5, 9, 11, 16], width <- [48, 80] do
      path = "/work/" <> String.duplicate("nested/", n) <> "研究  notes/private.json"
      state = put_in(ctx.state, [Access.key!(:references), :config_path], path)
      review = state |> scope() |> press("enter")
      frame = %ExRatatui.Frame{width: width, height: 32}
      painted = screen_at(review, frame)
      assert painted =~ "private.json"
      assert painted =~ "My settings"
      assert TUI.MCPForm.summary(review.tools.mcp_flow.questionnaire, %{id: "scope"}) =~ path
    end

    refute File.exists?(ctx.path)
  end

  test "a custom project path is displayed and only used after explicit selection", ctx do
    path = Path.join(ctx.tmp_dir, "custom.json")
    state = put_in(ctx.state, [Access.key!(:references), Access.key!(:mcp_config)], path)
    review = state |> scope() |> press("down") |> press("enter")
    assert screen(review) =~ "custom.json"
    assert screen(review) =~ "This repository"
    refute File.exists?(path)
    done = review |> press("enter") |> result()
    assert done.tools.mcp_flow.notice =~ path
    assert {:ok, [%{"name" => "demo"}]} = MCPConfig.read(path)
    refute File.exists?(ctx.path)
  end

  test "typed verbs refresh the manager, surface actual results and keep additions local to this session",
       ctx do
    File.write!(
      Path.join(ctx.tmp_dir, "demo.json"),
      ~s({"mcpServers":{"docs":{"url":"https://example.test"}}})
    )

    added = ctx.state |> command("/mcp add demo.json") |> result()
    assert_receive {:added_mcp, [%{"name" => "docs"}]}
    assert added.tools.mcp_flow.notice =~ "this session"
    assert added.lines == ctx.state.lines
    assert [%{name: "docs"}] = added.tools.mcp_flow.statuses
    refute File.exists?(ctx.path)

    moved =
      for {line, name} <- [{"/mcp reconnect docs", "docs"}, {"/mcp reconnect", :all}],
          reduce: added do
        state ->
          refreshed = state |> press("esc") |> command(line) |> result()
          assert_receive {:reconnected_mcp, ^name}
          refreshed
      end

    removed = moved |> press("esc") |> command("/mcp remove docs") |> result()
    assert_receive {:removed_mcp, "docs"}
    assert removed.tools.mcp_flow.statuses == []
    assert removed.tools.mcp_flow.notice =~ "removed"
    assert (removed |> press("esc") |> command("/mcp list")).tools.mcp_flow.mode == :list
  end

  test "reconnecting a named server puts the next action on that server, even on failure" do
    statuses = [
      %{name: "docs", transport: "stdio", enabled?: true, tool_count: 1, error: nil},
      %{name: "build", transport: "http", enabled?: false, tool_count: 0, error: nil}
    ]

    session = fake_session(snapshot("01MULTI"), mcp_statuses: statuses)
    running = tui(session: session) |> command("/mcp reconnect build")
    assert_receive {:mcp_ui_result, ^session, token, action, :ok, ^statuses, tools}
    assert_receive {:reconnected_mcp, "build"}
    reply = {:mcp_ui_result, session, token, action, {:error, :server_disabled}, statuses, tools}
    assert {:noreply, done} = TUI.handle_info(reply, running)
    assert screen(done) =~ "Press o"
    assert screen(done) =~ "› build"
    assert screen(done) =~ "1 tool"
    refute screen(done) =~ "1 tools"

    enabled = done |> press("o") |> result()
    assert_receive {:mcp_enabled, "build", true}
    refute_received {:mcp_enabled, "docs", _}
    assert screen(enabled) =~ "› build"
  end

  test "a session import selects the new server and shows its connection error", ctx do
    statuses = [
      %{name: "docs", transport: "stdio", enabled?: true, tool_count: 0, error: "unrelated"}
    ]

    session = fake_session(snapshot("01ADD"), mcp_statuses: statuses)

    File.write!(
      Path.join(ctx.tmp_dir, "demo.json"),
      ~s({"mcpServers":{"build":{"url":"https://example.test"}}})
    )

    added = tui(session: session, cwd: ctx.tmp_dir) |> command("/mcp add demo.json") |> result()
    assert screen(added) =~ "› build"
    assert screen(added) =~ "the server offered no tools"
    assert added.tools.mcp_flow.notice =~ "this session"
    assert added.tools.mcp_flow.notice =~ "1 connection error"
    refute screen(added) =~ "unrelated"
  end

  test "an empty import and a reconnect with no servers report that nothing changed", ctx do
    File.write!(Path.join(ctx.tmp_dir, "empty.json"), ~s({"mcpServers":{}}))
    empty = ctx.state |> command("/mcp add empty.json") |> result()
    assert empty.tools.mcp_flow.notice =~ "No MCP servers in"
    assert empty.tools.mcp_flow.notice =~ "empty.json"
    retried = empty |> press("esc") |> command("/mcp reconnect") |> result()
    assert retried.tools.mcp_flow.notice =~ "No enabled MCP servers"
  end

  test "reconnecting all servers highlights the first connection error" do
    statuses = [
      %{name: "docs", transport: "stdio", enabled?: true, tool_count: 1, error: nil},
      %{name: "build", transport: "http", enabled?: true, tool_count: 0, error: "offline"}
    ]

    session = fake_session(snapshot("01ALL"), mcp_statuses: statuses)
    done = tui(session: session) |> command("/mcp reconnect") |> result()
    assert screen(done) =~ "› build"
    assert screen(done) =~ "Connection error: offline"
    assert done.tools.mcp_flow.notice =~ "1 connection error"
  end

  test "missing server messages name the attempted server in the empty manager", %{tmp_dir: cwd} do
    {session, _provider} = SessionFixtures.start_session(SessionFixtures.runtime(cwd), [])
    state = tui(session: session, cwd: cwd)

    for verb <- ["remove", "reconnect"] do
      done = state |> command("/mcp #{verb} absent") |> result()
      assert screen(done) =~ "No MCP server named absent"
      refute screen(done) =~ ":unknown_server"
      assert done.tools.mcp_flow.statuses == []
    end
  end

  test "malformed, unavailable, busy and denied mutations never silently open the list", ctx do
    invalid = command(ctx.state, "/mcp oops")
    assert screen(invalid) =~ "usage: /mcp"
    assert invalid.tools.mcp_flow == nil
    missing = invalid |> command("/mcp add missing.json") |> result()
    assert missing.tools.mcp_flow.notice =~ "could not read"
    assert missing.tools.mcp_flow.notice =~ "missing.json"

    busy =
      put_in(ctx.state, [Access.key!(:conversation), Access.key!(:busy?)], true)
      |> command("/mcp remove docs")

    assert screen(busy) =~ "wait for it to finish"
    assert busy.tools.mcp_flow == nil
    assert command(busy, "/mcp list").tools.mcp_flow.mode == :list

    restricted =
      put_in(ctx.state, [Access.key!(:tool_choices), Access.key!(:command_policy)], fn
        {:mcp_remove, "docs"} -> {:deny, "Keep docs online"}
        _ -> :allow
      end)

    denied = command(restricted, "/mcp remove docs")
    assert screen(denied) =~ "Keep docs online"
    refute_received {:removed_mcp, _}
  end

  test "an active dialogue and a host command both own their input", ctx do
    dialogue =
      put_in(ctx.state, [Access.key!(:conversation), Access.key!(:feedback)], %Dialogue{})

    waiting = command(dialogue, "/mcp remove docs")
    assert screen(waiting) =~ "finish the feedback"
    assert waiting.tools.mcp_flow == nil
    custom = tui(session: ctx.session, commands: [Custom]) |> command("/mcp reconnect")
    assert screen(custom) =~ "custom reconnect"
    assert custom.tools.mcp_flow == nil
    refute_received {:removed_mcp, _}
    refute_received {:reconnected_mcp, _}
  end
end
