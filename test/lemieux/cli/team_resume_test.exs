defmodule Lemieux.CLI.TeamResumeTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.CLI.{ConfigReload, Diagnostics, Options, ProviderMux, Runtime, TeamPlan, Teams}
  alias Lemieux.Conversation.Command
  alias Lemieux.Entry
  alias Lemieux.Extensions.Planning
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias LemieuxTest.{Paths, SessionFixtures}

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  setup ctx do
    File.mkdir_p!(Path.join(ctx.tmp_dir, ".git"))

    host = [
      supervisor: ctx.runtime,
      store: ctx.store,
      provider: Scripted.new([]),
      cwd: ctx.tmp_dir,
      state_dir: nil,
      interactive?: true
    ]

    %{host: host}
  end

  defp options(flags, config \\ "none") do
    {:ok, options} =
      Options.parse(["--config", config, "--no-sandbox", "--model", "test:lead" | flags],
        command: :tui
      )

    options
  end

  defp pending_plan(ctx, flags \\ ~w(--team)) do
    options = options(flags)
    {:ok, lead} = Runtime.start_session(options, ctx.host)
    selected = Teams.models(lead)

    spec = %{
      mode: Teams.requested_mode(options),
      lead: selected.lead,
      member: selected.member,
      goal: "Audit the API",
      success: "",
      constraints: ""
    }

    assert {:ok, _} = TeamPlan.begin(lead, spec)

    assert {:ok, _} =
             Planning.new(lead, [%{"title" => "Review the client", "status" => "pending"}])

    SessionFixtures.stop(ctx, lead)
  end

  test "cold setup restores swarm mode without granting the previously selected provider", ctx do
    id = pending_plan(ctx, ~w(--swarm --team-model previous:worker))
    explicit = options(["--resume", id, "--team"])
    assert {:ok, prepared} = Runtime.prepare(explicit, ctx.host)
    assert Diagnostics.report(explicit, prepared)["teams"]["mode"] == "orchestrated"
    assert {:ok, explicit_lead} = Runtime.start(prepared)
    assert {:ok, %{spec: %{mode: "orchestrated"}}} = TeamPlan.review(explicit_lead)
    SessionFixtures.stop(ctx, explicit_lead)

    resume = options(["--resume", id])
    assert {:ok, prepared} = Runtime.prepare(resume, ctx.host)
    assert Diagnostics.report(resume, prepared)["teams"]["mode"] == "swarm"
    assert {:ok, lead} = Runtime.start(prepared)
    assert %{member: "auto"} = Teams.models(lead)
    assert {:ok, _} = TeamPlan.approve(lead, 1)
    tool = Enum.find(Session.tools(lead), &(Tool.name(&1) == "team"))
    offer = %{"action" => "offer", "task" => "Review the client"}
    assert {:ok, _} = Tool.invoke(tool, offer, %{session: lead, offered?: true})
    assert {:ok, %{"mode" => "swarm"}} = Team.roster(lead)
    assert {:error, :busy} = ConfigReload.restart_status(lead)
    assert Scripted.requests(ctx.host[:provider]) == []
    assert :ok = Team.stop(lead)
    assert :current = ConfigReload.restart_status(lead)
    GenServer.stop(lead)
  end

  test "replanning follows a mode change, including after a cold restart", ctx do
    id = pending_plan(ctx, ["--swarm"])
    resume = options(["--resume", id])
    assert {:ok, lead} = Runtime.start_session(resume, ctx.host)
    assert {:ok, _} = TeamPlan.approve(lead, 1)
    tool = Enum.find(Session.tools(lead), &(Tool.name(&1) == "team"))
    mode = %{"action" => "mode", "mode" => "swarm"}
    assert {:ok, _} = Tool.invoke(tool, mode, %{session: lead, offered?: true})
    assert :ok = Team.mode(lead, "orchestrated")
    assert {:ok, prompt} = TeamPlan.revise(lead, "Check both clients")
    assert prompt =~ "mode is orchestrated"

    assert {:ok, _} =
             Planning.new(lead, [%{"title" => "Check both clients", "status" => "pending"}])

    assert {:ok, %{revision: 2, spec: %{mode: "orchestrated"}}} = TeamPlan.review(lead)
    assert :ok = Team.stop(lead)
    SessionFixtures.stop(ctx, lead)
    assert {:ok, prepared} = Runtime.prepare(resume, ctx.host)
    assert Diagnostics.report(resume, prepared)["teams"]["mode"] == "orchestrated"
    assert {:ok, lead} = Runtime.start(prepared)
    assert {:ok, %{revision: 2, spec: %{mode: "orchestrated"}}} = TeamPlan.review(lead)
    assert {:ok, execute} = TeamPlan.approve(lead, 2)
    assert execute =~ "Assign scoped work directly"
    refute execute =~ "peers to claim"
    assert Scripted.requests(ctx.host[:provider]) == []
    SessionFixtures.stop(ctx, lead)
  end

  test "a wizard resume refuses missing planning hooks before starting a session", ctx do
    id = pending_plan(ctx)
    resume = options(["--resume", id])
    assert {:error, reason} = Runtime.start_session(resume, Keyword.put(ctx.host, :hooks, []))
    assert reason =~ "planning"
    assert {:ok, prepared} = Runtime.prepare(resume, ctx.host)
    assert {:error, ^reason} = Runtime.start(prepared, hooks: [])

    config = Paths.write_config(ctx.tmp_dir, %{"disabled_extensions" => ["planning"]})
    assert {:error, ^reason} = Runtime.start_session(options(["--resume", id], config), ctx.host)
    assert Scripted.requests(ctx.host[:provider]) == []
  end

  test "declining Teams on a pending wizard resume cannot grant ordinary writes", ctx do
    id = pending_plan(ctx)
    resume = options(["--resume", id, "--no-team"])
    assert {:ok, prepared} = Runtime.prepare(resume, ctx.host)
    assert {:error, _} = Runtime.start(prepared, hooks: [])

    provider =
      Scripted.new([
        Scripted.tool_call("attempt", "write", %{"path" => "marker", "content" => "unsafe"}),
        Scripted.complete("Waiting")
      ])

    assert {:ok, lead} = Runtime.start(prepared, provider: provider)
    refute "team" in Session.snapshot(lead).tools
    assert {:ok, result} = Session.await(lead, "Write now")

    assert Enum.any?(result.entries, fn
             %{type: :tool_result, payload: %{"call_id" => "attempt", "outcome" => "denied"}} ->
               true

             _ ->
               false
           end)

    refute File.exists?(Path.join(ctx.tmp_dir, "marker"))
    assert ^id = SessionFixtures.stop(ctx, lead)

    assert {:ok, restored} = Runtime.start_session(options(["--resume", id]), ctx.host)
    assert {:ok, _} = TeamPlan.approve(restored, 1)
    GenServer.stop(restored)
  end

  test "a cold lead reviews its existing draft and projects the approved plan exactly once",
       ctx do
    id = pending_plan(ctx)
    provider = Scripted.new([Scripted.complete("Reviewed")])
    host = Keyword.put(ctx.host, :provider, provider)
    assert {:ok, lead} = Runtime.start_session(options(["--resume", id]), host)
    assert {:ok, %{revision: 1}} = TeamPlan.review(lead)
    assert :ok = Teams.select_model(lead, "lead")
    assert Teams.models(lead).member == "lead"
    tool = Enum.find(Session.tools(lead), &(Tool.name(&1) == "team"))
    spawn = %{"action" => "spawn", "task" => "Start prematurely"}

    assert {:error, "Team: not_authorized"} =
             Tool.invoke(tool, spawn, %{session: lead, offered?: true})

    assert {:error, :no_team} = Team.snapshot(lead)
    assert {:ok, _} = Session.disable_tools(lead, ["team"])
    assert {:error, :teams_disabled} = Teams.select_model(lead, "auto")
    assert {:ok, _} = Session.enable_tools(lead, ["team"])
    assert Scripted.requests(provider) == []
    assert {:ok, _} = TeamPlan.approve(lead, 1)
    assert :ok = TeamPlan.authorize(lead)
    assert {:ok, _} = Session.await(lead, "Continue")
    assert [request] = Scripted.requests(provider)

    assert Enum.count(request.entries, fn entry ->
             String.contains?(entry.payload["text"] || "", "Review the client")
           end) == 1

    GenServer.stop(lead)
  end

  test "interactive resume respects a sitting's opt-out even for a recorded team",
       %{host: host} = ctx do
    for flag <- ~w(--no-team --no-delegate) do
      {:ok, first} = Runtime.start_session(options(["--team"]), host)
      assert "team_write" in Session.snapshot(first).tools
      id = SessionFixtures.stop(ctx, first)
      {:ok, restored} = Runtime.prepare(Runtime.resume_options(options([]), id), host)
      assert Command.Team in restored.harness.commands

      resumed = Runtime.resume_options(options([flag]), id)
      assert {:ok, prepared} = Runtime.prepare(resumed, host)
      refute Command.Team in prepared.harness.commands
      assert {:ok, session} = Runtime.start(prepared)
      refute "team" in Session.snapshot(session).tools
      refute "team_write" in Session.snapshot(session).tools
      GenServer.stop(session)
    end
  end

  test "a team request for one session never equips unrelated history", %{host: host} = ctx do
    for flag <- ~w(--team --swarm) do
      {:ok, first} = Runtime.start_session(options(["--no-team"]), host)
      id = SessionFixtures.stop(ctx, first)
      resumed = Runtime.resume_options(options([flag]), id)
      assert {:ok, session} = Runtime.start_session(resumed, host)
      refute "team" in Session.snapshot(session).tools
      GenServer.stop(session)
    end
  end

  test "run rejects upgrading an ordinary transcript and keeps a model preference inert",
       %{host: host} = ctx do
    host = Keyword.put(host, :interactive?, false)
    {:ok, first} = Runtime.start_session(options([]), host)
    id = SessionFixtures.stop(ctx, first)
    args = ["--config", "none", "--no-sandbox", "--resume", id]

    for flag <- ~w(--team --swarm) do
      {:ok, options} = Options.parse(args ++ [flag], command: :run)
      assert {:error, reason} = Runtime.prepare(options, host)
      assert reason =~ "--resume"
      assert reason =~ "new session"
    end

    {:ok, options} = Options.parse(args ++ ~w(--team-model worker:small), command: :run)
    assert {:ok, prepared} = Runtime.prepare(options, host)
    refute Command.Team in prepared.harness.commands
  end

  test "a cold lead keeps its custom prompt and can explicitly reopen a settled reader", ctx do
    config = Path.join(ctx.tmp_dir, "config.json")
    profiles = %{"researcher" => %{"model" => "worker:evidence"}}
    File.write!(config, JSON.encode!(%{"teams" => %{"profiles" => profiles}}))
    File.chmod!(config, 0o600)

    {host, lead, _worker} = scripts(ctx, "spawn", "first report")

    {:ok, first} =
      Runtime.start_session(options(["--team", "--system", "Be precise."], config), host)

    assert {:ok, %{stop_reason: :stop}} = Session.await(first, "Start the investigation")

    assert {:ok,
            %{
              "members" => [
                %{"session_id" => child, "status" => "idle", "result" => "first report"}
              ]
            }} = Team.roster(first)

    assert Enum.map(Scripted.requests(lead), & &1.system) == List.duplicate("Be precise.", 3)
    {:ok, owner} = Team.lookup(ctx.runtime, Session.id(first))
    ref = Process.monitor(owner)
    id = SessionFixtures.stop(ctx, first)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}

    {host, lead, worker} = scripts(ctx, "reopen", "follow-up report")
    {:ok, resumed} = Runtime.start_session(options(["--resume", id], config), host)
    assert {:error, :no_team} = Team.lookup(ctx.runtime, id)
    assert Scripted.requests(worker) == []
    assert {:ok, %{stop_reason: :stop}} = Session.await(resumed, "Investigate further")

    assert {:ok, %{"members" => [%{"session_id" => ^child, "result" => "follow-up report"}]}} =
             Team.roster(resumed)

    assert Enum.map(Scripted.requests(lead), & &1.system) == List.duplicate("Be precise.", 3)
    assert [request] = Scripted.requests(worker)

    assert Enum.any?(request.entries, fn entry ->
             entry.type == :assistant and
               Entry.content_text(entry.payload["content"]) == "first report"
           end)

    assert :ok = Team.stop(resumed)
    GenServer.stop(resumed)
  end

  defp scripts(ctx, action, report) do
    args = %{"action" => action, "name" => "facts", "task" => "Investigate the boundary"}

    lead =
      Scripted.new([
        Scripted.tool_call(action, "team", args),
        Scripted.tool_call("wait-" <> action, "team", %{"action" => "wait"}),
        Scripted.complete("Checked")
      ])

    worker = Scripted.new([Scripted.complete(report)])
    provider = ProviderMux.new([{"worker", worker}], lead)
    {Keyword.merge(ctx.host, provider: provider, interactive?: false), lead, worker}
  end
end
