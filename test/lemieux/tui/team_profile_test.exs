defmodule Lemieux.TUI.TeamProfileTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.Agent.Team
  alias Lemieux.CLI.{Options, Runtime}
  alias Lemieux.Conversation.Command.Builtin
  alias Lemieux.Conversation.Command.Team, as: Command
  alias Lemieux.Extensions.Team, as: Teams
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Session.Setup
  alias Lemieux.Tool
  alias Lemieux.Tools
  alias Lemieux.TUI
  alias Lemieux.TUI.TaskPanel
  alias LemieuxTest.GitFixture
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup_all do
    GitFixture.seed(%{"mix.exs" => "# fixture\n"})
  end

  setup {SessionFixtures, :runtime}

  defp harness(opts \\ []) do
    base = Harness.new(tools: [Tools.Read], commands: Builtin.elixir())
    {:ok, harness} = Harness.assemble(base, [{Teams, [commands: [Command]] ++ opts}])
    harness
  end

  defp grant(session) do
    Enum.filter(Session.tools(session), &(Tool.name(&1) in ~w(team team_write)))
  end

  defp enabled(session),
    do: for(tool <- Session.tool_status(session), tool.enabled?, do: tool.name)

  defp cli(host, flags) do
    {:ok, options} = Options.parse(~w(--config none --no-sandbox --browser none) ++ flags)
    {:ok, prepared} = Runtime.prepare(options, host)
    {:ok, standard} = Runtime.standard_tools(options, host)
    {:ok, session} = Runtime.start(prepared)

    tui(
      session: session,
      id: Session.id(session),
      harness: prepared.harness,
      standard_tools: standard
    )
  end

  defp recorded(session), do: Setup.recorded_config(Session.snapshot(session).entries)

  test "a cold CLI resume after a round trip rebuilds Teams once under the new host policy",
       ctx do
    host = [
      provider: Scripted.new([]),
      supervisor: ctx.runtime,
      store: ctx.store,
      cwd: GitFixture.checkout(ctx, "project"),
      state_dir: Path.join(ctx.tmp_dir, "state"),
      interactive?: true
    ]

    state = cli(host, ~w(--team --model test:lead))
    session = state.session
    original = recorded(session)
    catalog = Session.tools(session)
    assert inspect(Teams) in original["harness_assembly"]["extensions"]
    assert "team_write" in enabled(session)
    disabled = ~w(read edit write grep glob team_write)
    assert {:ok, _} = Session.disable_tools(session, disabled)
    evaluating = command(state, "/elixir")
    assert evaluating.elixir_mode?
    assert evaluating.tools[:profile_return]
    refute recorded(session)["harness_assembly"]
    assert Enum.sort(disabled) == recorded(session)["disabled_tools"]
    ordinary = command(evaluating, "/elixir")
    refute ordinary.elixir_mode?
    refute ordinary.tools[:profile_return]
    assert Enum.sort(disabled) == recorded(session)["disabled_tools"]
    assert Session.tools(session) == catalog
    assert recorded(session)["harness_assembly"] == original["harness_assembly"]
    Runtime.stop_session(session)

    resumed = cli(host, ["--resume", state.id])
    assert Command in resumed.conversation.commands
    assert Enum.map(grant(resumed.session), &Tool.name/1) == ~w(team team_write)
    assert "team" in enabled(resumed.session)
    active = enabled(resumed.session)
    assert Enum.all?(disabled, &(&1 not in active))
    system = recorded(resumed.session)["system"]
    assert length(String.split(system, "Lead a team")) == 2
    Runtime.stop_session(resumed.session)

    restricted = cli(host, ["--resume", state.id, "--no-team"])
    assert grant(restricted.session) == []
    refute recorded(restricted.session)["system"] =~ "Lead a team"
    assert Scripted.requests(host[:provider]) == []
    Runtime.stop_session(restricted.session)
  end

  test "a changed catalog cannot revive an older grant", ctx do
    harness = harness(workspace: [directory: Path.join(ctx.tmp_dir, "teams")])
    {parent, _} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir, harness: harness)
    state = tui(session: parent, harness: harness, standard_tools: [Tools.Read])
    evaluating = command(state, "/elixir")
    assert evaluating.elixir_mode?
    assert {:ok, _} = Session.set_tools(parent, [Tools.Eval])
    changed = command(evaluating, "/elixir")
    assert lmx_text(changed) =~ "Tools changed"
    assert Session.tools(parent) == [Tools.Eval]
    refute recorded(parent)["harness_assembly"]
  end

  test "a host without Teams keeps normal profile replacement semantics", ctx do
    {parent, _} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir, tools: [Tools.Read])
    assert {:ok, _} = Session.disable_tools(parent, ["read"])
    state = tui(session: parent, commands: Builtin.elixir(), standard_tools: [Tools.Read])
    evaluating = command(state, "/elixir")
    assert evaluating.elixir_mode?
    refute evaluating.tools[:profile_return]
    refute command(evaluating, "/elixir").elixir_mode?
    assert enabled(parent) == ["read"]
  end

  test "both mode changes retain the exact team grant and explicit disables", ctx do
    harness = harness(workspace: [directory: Path.join(ctx.tmp_dir, "teams")])
    {parent, _} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir, harness: harness)
    active = grant(parent)
    assert Enum.map(active, &Tool.name/1) == ~w(team team_write)
    assert {:ok, _} = Session.disable_tools(parent, ["team_write"])

    state = tui(session: parent, harness: harness, standard_tools: [Tools.Read])
    evaluating = command(state, "/elixir")
    assert evaluating.elixir_mode?
    assert enabled(parent) == ~w(elixir ask_user team)
    assert grant(parent) == active

    assert {:ok, _} = Session.enable_tools(parent, ["team_write"])
    assert {:ok, _} = Session.disable_tools(parent, ["team"])
    ordinary = command(evaluating, "/elixir")
    refute ordinary.elixir_mode?
    assert enabled(parent) == ~w(read team_write)
    assert grant(parent) == active
  end

  test "a restricted session never gains tools from another session's standard catalog", ctx do
    standard = harness(workspace: [directory: Path.join(ctx.tmp_dir, "teams")]).tools
    {parent, _} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir, tools: [Tools.Read])
    state = tui(session: parent, commands: Builtin.elixir(), standard_tools: standard)
    ordinary = state |> command("/elixir") |> command("/elixir")
    refute ordinary.elixir_mode?
    assert Session.tools(parent) == [Tools.Read]
  end

  test "resume keeps /team inspection and the resumed session's narrower grant", ctx do
    writer = harness(workspace: [directory: Path.join(ctx.tmp_dir, "teams")])
    {first, _} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir, harness: writer)
    first_ref = Process.monitor(first)
    {second, lead} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir, harness: harness())
    id = Session.id(second)
    attrs = %{"action" => "spawn", "name" => "qa", "task" => "Check transcripts"}
    peer = Scripted.new([Scripted.complete("transcripts verified")])

    assert {:ok, _} = Team.command(second, attrs, providers: %{"researcher" => peer})
    assert {:ok, _} = Team.command(second, %{"action" => "wait", "until" => "idle"})

    changing =
      tui(
        session: first,
        id: Session.id(first),
        harness: writer,
        standard_tools: writer.tools,
        resume_session: fn ^id, _ -> {:ok, second} end
      )
      |> command("/elixir")
      |> command("/resume " <> id)

    assert_receive {:resume_result, ^id, {:ok, _, _}} = reply
    assert {:noreply, resumed} = TUI.handle_info(reply, changing)
    assert_receive {:DOWN, ^first_ref, :process, ^first, :normal}
    assert resumed.session == second
    refute resumed.tools[:profile_return]
    token = TaskPanel.cache(resumed).token
    assert_receive {:tasks_result, ^second, ^token, :snapshot, {:ok, _}}

    draft = type(resumed, "/team board @qa")
    assert draft.references.fuzzy == nil
    assert draft.references.index == nil
    assert draft.references.refreshed_at == nil
    checking = press(draft, "enter")
    assert_receive {:team_result, {^second, _}} = answer
    assert {:noreply, inspected} = TUI.handle_info(answer, checking)
    assert lmx_text(inspected) =~ "transcripts verified"
    ordinary = inspected |> command("/elixir") |> command("/elixir")
    refute ordinary.elixir_mode?
    assert enabled(second) == ~w(read team)
    assert Scripted.requests(lead) == []
    assert :ok = Team.stop(second)
  end
end
