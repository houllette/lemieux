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
