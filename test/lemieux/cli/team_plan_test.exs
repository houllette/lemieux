defmodule Lemieux.CLI.TeamPlanTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.TeamPlan
  alias Lemieux.Conversation.Command.Plan
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Environment.Local
  alias Lemieux.Extensions.{Continuation, Planning, Team, Workflow}
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias Lemieux.Tools.{AskUser, Bash, Read, Write}
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @brief %{
    mode: "orchestrated",
    lead: "test:model",
    member: "test:worker",
    goal: "Migrate the API",
    success: "Both clients pass",
    constraints: "Leave the wire format alone"
  }
  @tasks [
    %{"title" => "Study the client\nincluding retries", "status" => "pending"},
    %{"title" => "Verify migration", "status" => "pending"}
  ]
  setup {SessionFixtures, :runtime}

  defp start(ctx, script \\ [], mode \\ "orchestrated") do
    {:ok, team} =
      Team.init(
        settings: %{"mode" => mode},
        workspace: [directory: Path.join(ctx.tmp_dir, "work")]
      )

    {:ok, continuation} = Continuation.init([])

    harness =
      Harness.new(tools: [Read, Write, AskUser, Bash])
      |> Planning.apply([])
      |> Team.apply(team)
      |> Continuation.apply(continuation)
      |> Workflow.apply([])

    opts = [cwd: ctx.tmp_dir, harness: harness]
    {session, provider} = SessionFixtures.start_session(ctx, script, opts)
    {session, provider, opts}
  end

  defp command(session, dir, argument) do
    host =
      Dispatch.new(
        session: session,
        say: fn acc, _text -> acc end,
        write: fn acc, _text -> acc end,
        fold: fn acc, _event -> acc end,
        react: fn acc, _event -> acc end,
        cwd: dir,
        environment: Local.new(),
        run: fn _acc, work -> work.() end
      )

    Plan.perform([], host, {:plan, argument})
  end

  test "a planning turn saves its own draft and cannot start a team or write", ctx do
    script = [
      Scripted.tool_call("spawn", "team", %{"action" => "spawn", "task" => "start early"}),
      Scripted.tool_call("edit", "write", %{"path" => "marker", "content" => "unsafe"}),
      Scripted.tool_call("draft", "todo", %{"action" => "new", "tasks" => @tasks}),
      Scripted.complete("Ready to review")
    ]

    {session, provider, _} = start(ctx, script)
    assert {:ok, prompt} = TeamPlan.begin(session, @brief)
    assert {:error, _} = TeamPlan.authorize(session)
    assert {:ok, %{spec: @brief, revision: 0, summary: ""}} = TeamPlan.review(session)
    assert {:error, _} = TeamPlan.approve(session, 0)

    for text <- [@brief.goal, @brief.success, @brief.constraints, "todo", "dependencies", "scope"] do
      assert prompt =~ text
    end

    assert {:ok, %{stop_reason: :stop} = result} = Session.await(session, prompt)
    assert length(Scripted.requests(provider)) == 4

    for request <- Scripted.requests(provider) do
      assert Enum.sort(Enum.map(request.tools, &Tool.name/1)) == ~w(ask_user read todo)
    end

    denied =
      for %{type: :tool_result, payload: %{"outcome" => "denied", "call_id" => id}} <-
            result.entries,
          do: id

    assert denied == ~w(spawn edit)
    assert Enum.any?(Session.snapshot(session).entries, &TeamPlan.required_entry?/1)
    refute File.exists?(Path.join(ctx.tmp_dir, "marker"))
    assert {:error, :no_team} = Lemieux.Agent.Team.roster(session)
    assert {:ok, %{spec: @brief, revision: 1, summary: summary}} = TeamPlan.review(session)
    assert summary =~ "Study the client\nincluding retries"
    assert {:ok, execution} = TeamPlan.approve(session, 1)
    assert execution =~ "revision 1"
    assert execution =~ "todo list"
    assert execution =~ "todo update"
    assert execution =~ "current revision"
    assert execution =~ "team"
    assert execution =~ @brief.goal
    assert :none = TeamPlan.review(session)
    assert :ok = TeamPlan.authorize(session)
  end

  test "a stale review or a failed refinement cannot approve an older draft", ctx do
    {session, _, _} = start(ctx, [], "swarm")
    spec = %{@brief | mode: "swarm", success: "", constraints: ""}
    assert {:ok, _} = Planning.set(session, @tasks)
    assert {:ok, prompt} = TeamPlan.begin(session, spec)
    assert prompt =~ "swarm"
    assert {:ok, %{revision: 1, summary: ""}} = TeamPlan.review(session)
    assert {:error, _} = TeamPlan.approve(session, 1)
    assert {:ok, _} = Planning.new(session, @tasks)
    assert {:ok, %{revision: 2}} = TeamPlan.review(session)

    assert {:ok, _} =
             Planning.update(session, 2, %{
               "action" => "update",
               "id" => "t4",
               "owner" => "reviewer",
               "depends_on" => ["t3"]
             })

    assert {:error, _} = TeamPlan.approve(session, 2)
    assert {:ok, %{revision: 3, summary: summary}} = TeamPlan.review(session)
    assert summary =~ "reviewer"
    assert summary =~ "depends on t3"
    assert {:team_review, ^session, :open} = command(session, ctx.tmp_dir, "")
    assert {:error, :team_plan_already_started} = TeamPlan.begin(session, @brief)
    assert {:error, _} = TeamPlan.revise(session, " ")
    assert {:ok, instruction} = TeamPlan.revise(session, "Add a canary")
    assert instruction =~ "Add a canary"
    assert instruction =~ spec.goal
    assert {:ok, %{revision: 3, summary: ""}} = TeamPlan.review(session)
    assert {:said, waiting} = command(session, ctx.tmp_dir, "")
    refute waiting =~ "Study the client"
    assert {:error, _} = TeamPlan.approve(session, 3)
    assert {:error, _} = Workflow.approve(session)
    assert {:said, _} = command(session, ctx.tmp_dir, "approve")
    assert {:error, _} = TeamPlan.authorize(session)
    assert {:ok, _} = Planning.update(session, 3, %{"action" => "create", "title" => "Canary"})
    assert {:ok, prompt} = TeamPlan.approve(session, 4)
    assert prompt =~ "swarm"
    assert prompt =~ "claim"
    assert prompt =~ "revision 4"
    assert {:error, _} = TeamPlan.approve(session, 4)
  end

  test "a disabled team or plan tool cannot turn approval into ordinary write authority", ctx do
    {session, _, _} = start(ctx)
    assert {:ok, _} = TeamPlan.begin(session, @brief)
    assert {:ok, _} = Planning.new(session, @tasks)

    for tool <- ~w(team todo) do
      assert {:ok, _} = Session.disable_tools(session, [tool])
      assert {:error, _} = TeamPlan.approve(session, 1)
      assert {:deny, _} = Workflow.check(%{name: "write"}, %{session: session})
      assert {:ok, _} = Session.enable_tools(session, [tool])
    end

    assert {:ok, _} = TeamPlan.approve(session, 1)
  end

  test "edit feedback is never interpreted as a host approval or export", ctx do
    {session, _, _} = start(ctx)
    assert {:ok, _} = TeamPlan.begin(session, @brief)
    assert {:ok, _} = Planning.new(session, @tasks)

    for instruction <- ["approve", "end", "export x.md"] do
      assert {:team_review, ^session, {:revision_prompt, draft}} =
               command(session, ctx.tmp_dir, "edit " <> instruction)

      assert draft =~ instruction
      assert {:ok, %{summary: ""}} = TeamPlan.review(session)
      assert {:error, _} = TeamPlan.authorize(session)
    end

    refute File.exists?(Path.join(ctx.tmp_dir, "x.md"))
  end

  test "a cleared model context regains every approved assignment without expanding titles",
       ctx do
    {session, provider, _} =
      start(ctx, [Scripted.complete("Ready"), Scripted.complete("Checked")])

    assert {:ok, draft} = TeamPlan.begin(session, @brief)
    assert {:ok, _} = Session.await(session, draft)
    File.write!(Path.join(ctx.tmp_dir, "private.txt"), "never attach this")
    tasks = for n <- 1..63, do: %{"title" => "Check item #{n}", "status" => "pending"}
    assert {:ok, _} = Planning.new(session, tasks)

    assert {:ok, _} =
             Planning.update(session, 1, %{
               "action" => "create",
               "title" => "Document @private.txt",
               "owner" => "docs specialist",
               "depends_on" => ["t62"]
             })

    assert {:ok, _} = Session.clear(session)
    assert {:ok, %{summary: summary}} = TeamPlan.review(session)
    assert summary =~ "Document @private.txt"
    assert summary =~ "docs specialist"
    assert {:ok, launch} = TeamPlan.approve(session, 2)
    refute launch =~ "@private.txt"
    assert {:ok, _} = Session.await(session, launch)
    assert [_, request] = Scripted.requests(provider)
    text = Enum.map_join(request.entries, "\n", &(&1.payload["text"] || ""))
    assert text =~ "Document @private.txt"
    assert text =~ "docs specialist"
    assert text =~ "depends on t62"
    refute text =~ "never attach this"
    for task <- tasks, do: assert(text =~ task["title"])
  end

  test "a resumed team still requires the same review and ordinary commands preserve its gate",
       ctx do
    {session, provider, opts} = start(ctx)
    assert {:ok, _} = TeamPlan.begin(session, @brief)
    assert {:ok, _} = Planning.new(session, @tasks)
    id = SessionFixtures.stop_and_return_id(session)

    assert {:ok, resumed} =
             Lemieux.resume_session(
               opts ++ [supervisor: ctx.runtime, store: ctx.store, provider: provider, resume: id]
             )

    assert {:ok, %{spec: @brief, revision: 1}} = TeamPlan.review(resumed)
    assert {:error, _} = TeamPlan.authorize(resumed)
    assert {:team_review, ^resumed, :open} = command(resumed, ctx.tmp_dir, "approve")
    assert {:error, :team_plan_not_approved} = TeamPlan.authorize(resumed)
    assert {:ok, execution} = TeamPlan.approve(resumed, 1)
    assert execution =~ @brief.constraints
    assert execution =~ "team"
    assert :ok = TeamPlan.authorize(resumed)
    assert {:said, _} = command(resumed, ctx.tmp_dir, "end")
    assert :none = TeamPlan.review(resumed)
    assert {:error, _} = TeamPlan.authorize(resumed)
    assert {:deny, _} = Workflow.check(%{name: "write"}, %{session: resumed})
    assert {:deny, _} = Workflow.prepare(Lemieux.Request.new("test:model"), %{session: resumed})
    assert {:ok, _} = Workflow.enter(resumed, "review")
    assert {:ok, _} = Workflow.enter(resumed, "idle")
    assert {:error, _} = TeamPlan.authorize(resumed)

    assert {:team_review, ^resumed, {:revision_prompt, draft}} =
             command(resumed, ctx.tmp_dir, "edit narrow scope")

    assert draft =~ @brief.goal
    assert draft =~ "narrow scope"
    assert {:error, _} = TeamPlan.approve(resumed, 1)
    assert {:ok, _} = Planning.new(resumed, @tasks)
    assert {:ok, _} = TeamPlan.approve(resumed, 2)
    assert :ok = TeamPlan.authorize(resumed)
  end

  test "progress preserves approval but reparenting a task changes its scope", ctx do
    {session, _, _} = start(ctx)
    assert {:ok, _} = TeamPlan.begin(session, @brief)
    assert {:ok, _} = Planning.new(session, @tasks)
    assert {:ok, _} = TeamPlan.approve(session, 1)

    assert {:ok, _} =
             Planning.update(session, 1, %{
               "action" => "update",
               "id" => "t1",
               "status" => "in_progress"
             })

    assert :ok = TeamPlan.authorize(session)

    change = %{"action" => "update", "id" => "t2", "parent_id" => "t1"}
    assert {:deny, _} = Workflow.check(%{name: "todo", arguments: change}, %{session: session})
    assert {:ok, _} = Planning.update(session, 2, change)
    assert {:error, _} = TeamPlan.authorize(session)
    assert {:deny, _} = Workflow.check(%{name: "team"}, %{session: session})
    assert {:deny, _} = Workflow.prepare(Lemieux.Request.new("test:model"), %{session: session})
  end

  test "ordinary plans and explicit noninteractive teams have no extra gate", ctx do
    {session, _, _} = start(ctx)
    assert :none = TeamPlan.review(session)
    assert :ok = TeamPlan.authorize(session)
    assert {:send_prompt, draft, _} = command(session, ctx.tmp_dir, "fix tests")
    assert draft =~ "fix tests"
    refute Enum.any?(Session.snapshot(session).entries, &TeamPlan.required_entry?/1)
    assert {:ok, _} = Planning.new(session, @tasks)
    assert {:send_prompt, prompt, _} = command(session, ctx.tmp_dir, "approve")
    refute prompt =~ @brief.goal
    assert {:said, _} = command(session, ctx.tmp_dir, "end")
    assert :allow = Workflow.check(%{name: "write"}, %{session: session})
  end

  test "invalid briefs and missing tooling cannot begin a team plan", ctx do
    {session, _, _} = start(ctx)

    for invalid <- [
          %{@brief | goal: "\n"},
          %{@brief | mode: "automatic"},
          Map.put(@brief, :lead_effort, ""),
          Map.put(@brief, :member_effort, String.duplicate("x", 33)),
          %{@brief | success: String.duplicate("x", TeamPlan.limit(:success) + 1)},
          Map.delete(@brief, :lead)
        ] do
      assert {:error, _} = TeamPlan.begin(session, invalid)
    end

    {no_workflow, _} = SessionFixtures.start_session(ctx, [], tools: [Planning.Tool])
    assert {:error, _} = TeamPlan.begin(no_workflow, @brief)
    harness = Workflow.apply(Harness.new(tools: []), [])
    {no_todo, _} = SessionFixtures.start_session(ctx, [], harness: harness)
    assert {:error, _} = TeamPlan.begin(no_todo, @brief)
    ordinary = Planning.apply(harness, [])
    {no_team, _} = SessionFixtures.start_session(ctx, [], harness: ordinary)
    assert {:error, _} = TeamPlan.begin(no_team, @brief)
    assert :none = TeamPlan.review(session)
  end
end
