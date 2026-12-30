defmodule Lemieux.TUI.TeamWizardTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport, only: [key: 1, screen_at: 2]

  alias ExRatatui.Event.Paste
  alias Lemieux.Agent.Team
  alias Lemieux.CLI.{Options, ProviderMux, Runtime, SessionSummary, TeamPlan}
  alias Lemieux.CLI.TUI, as: Host
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias Lemieux.TUI
  alias LemieuxTest.{SessionFixtures, Sync}

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  defmodule Catalog do
    @behaviour Lemieux.Provider
    @impl true
    defdelegate run(agent, request, emit), to: Scripted
    @impl true
    def available_models(_agent, _opts), do: ~w(planner:expert peer:worker)
  end

  @goal "Diagnose search latency"
  @done "Report the p99 and verify the cause"
  @scope "Do not edit production files"
  @change "Include the cold cache"

  defp draft(id, title) do
    task = %{"title" => title, "status" => "pending"}
    Scripted.tool_call(id, "todo", %{"action" => "new", "tasks" => [task]})
  end

  defp launch(ctx, script, flags) do
    {Scripted, lead} = planner = Scripted.new(script)
    {Scripted, worker} = member = Scripted.new([Scripted.complete("Confirmed cache miss")])
    direct = Scripted.new([])
    routes = [{"planner", {Catalog, lead}}, {"peer", {Catalog, worker}}]
    args = ["--config", "none", "--no-sandbox", "--model", "test:base" | flags]
    {:ok, options} = Options.parse(args, command: :tui)
    tasks = Lemieux.Supervisor.task_supervisor(ctx.runtime)

    opts = [
      provider: ProviderMux.new(routes, direct),
      supervisor: ctx.runtime,
      store: ctx.store,
      interactive?: true,
      cwd: ctx.tmp_dir,
      state_dir: nil
    ]

    {:ok, app} =
      TUI.start_link(
        name: nil,
        test_mode: {100, 30},
        task_supervisor: tasks,
        start_async: fn app ->
          {:ok, session, ready} = Host.prepare_start(options, opts, app, tasks)
          {:ok, session, Keyword.put(ready, :first_run, nil)}
        end
      )

    :ok = Sync.state(app, &(&1.user_state.resume.startup_status == :ready))
    %{app: app, initial: state(app), direct: direct, planner: planner, member: member}
  end

  defp state(app), do: :sys.get_state(app).user_state
  defp screen(state), do: screen_at(state, %ExRatatui.Frame{width: 100, height: 30})

  defp send_keys(app, keys) do
    Enum.each(keys, fn
      {:paste, text} -> ExRatatui.Runtime.inject_event(app, %Paste{content: text})
      code -> ExRatatui.Runtime.inject_event(app, key(code))
    end)
  end

  defp await(app, keys, condition) do
    :ok = Sync.state(app, &condition.(&1.user_state), fn -> send_keys(app, keys) end)
    state(app)
  rescue
    error in ExUnit.AssertionError ->
      reraise "Did not reach the expected screen\n#{screen(state(app))}\n#{Exception.message(error)}",
              __STACKTRACE__
  end

  defp brief(app) do
    keys = [
      "enter",
      {:paste, @done},
      "enter",
      {:paste, @scope},
      "enter",
      "enter",
      {:paste, "planner:expert"},
      "enter",
      {:paste, "peer:worker"},
      "enter"
    ]

    await(app, keys, &match?(%{modal: %{kind: :team_setup, review?: true}}, &1))
  end

  defp review?(state, revision) do
    match?(%{kind: :team_review, stage: :review, review: %{revision: ^revision}}, state.modal)
  end

  defp with_team(ctx, script, test) do
    %{app: app} = run = launch(ctx, script, ["--team", "--prompt", @goal])

    try do
      brief(app)
      test.(run)
    after
      GenServer.stop(app)
      Runtime.stop_sessions(ctx.runtime)
    end
  end

  test "a compact paste reaches the planner in full and stays out of the new composer", ctx do
    script = [draft("first", "Trace retries"), Scripted.complete("Check both paths")]
    %{app: app} = run = launch(ctx, script, [])
    goal = String.duplicate("Reproduce the timeout. ", 55) <> "Verify the fix."

    try do
      tasks = await(app, [{:paste, goal}, "f6"], &match?(%{modal: %{kind: :tasks}}, &1))
      assert tasks.terminal.pastes
      assert TUI.Pastes.text(tasks) == goal
      wizard = await(app, ["g"], &match?(%{modal: %{kind: :team_setup}}, &1))
      assert ExRatatui.textarea_get_value(wizard.modal.inputs.goal) == goal
      brief(app)
      assert Scripted.requests(run.planner) == []
      planned = await(app, ["enter"], &review?(&1, 1))
      assert planned.modal.review.spec.goal == goal
      assert planned.terminal.pastes == nil
      assert TUI.Pastes.text(planned) == ""
      assert Scripted.requests(run.direct) == []
      assert Scripted.requests(run.member) == []
    after
      GenServer.stop(app)
      Runtime.stop_sessions(ctx.runtime)
    end
  end

  test "slash commands send literal revisions and open the current draft for confirmation", ctx do
    File.write!(Path.join(ctx.tmp_dir, "private.txt"), "File contents are outside the brief")

    script = [
      draft("one", "Trace the warm path"),
      Scripted.complete("Review the draft"),
      draft("two", "Check warm and cold requests"),
      Scripted.complete("Changed the plan")
    ]

    with_team(ctx, script, fn %{app: app} = run ->
      first = await(app, ["enter"], &review?(&1, 1))
      await(app, ["esc"], &is_nil(&1.modal))
      command = "/plan edit Include the cold cache, skip @private.txt for now"
      second = await(app, [{:paste, command}, "enter"], &review?(&1, 2))
      assert screen(second) =~ "Check warm and cold requests"
      [_, _, revision, _] = Scripted.requests(run.planner)
      feedback = for %{type: :user, payload: payload} <- revision.entries, do: payload["text"]
      assert Enum.any?(feedback, &String.contains?(&1, "skip @private.txt"))
      refute Enum.any?(feedback, &String.contains?(&1, "File contents are outside the brief"))

      await(app, ["esc"], &is_nil(&1.modal))
      opened = await(app, [{:paste, "/plan approve"}, "enter"], &review?(&1, 2))
      assert screen(opened) =~ "Check warm and cold requests"
      assert {:error, :team_plan_not_approved} = TeamPlan.authorize(first.session)
      assert length(Scripted.requests(run.planner)) == 4
      assert Scripted.requests(run.member) == []
    end)
  end

  test "an approval queued before a draft exists cannot authorize the resulting plan", ctx do
    parent = self()

    hold = fn _request ->
      send(parent, {:planning, self()})

      receive do
        :release -> draft("late", "The previously unseen assignment")
      after
        60_000 -> Scripted.complete("Timed out")
      end
    end

    with_team(ctx, [hold, Scripted.complete("Review the plan")], fn %{app: app} = run ->
      busy = await(app, ["enter"], & &1.conversation.busy?)
      assert_receive {:planning, provider}
      keys = [{:paste, "/plan approve"}, "tab"]
      queued = await(app, keys, &(&1.history.queued == ["/plan approve"]))
      assert queued.session_view.plan == []
      send(provider, :release)
      opened = await(app, [], &review?(&1, 1))
      assert screen(opened) =~ "The previously unseen assignment"
      assert opened.history.queued == []
      assert {:error, :team_plan_not_approved} = TeamPlan.authorize(busy.session)
      assert Scripted.requests(run.member) == []
    end)
  end

  test "a mode switch during a revised plan requires viewing the new mode", ctx do
    script = [
      draft("first", "Check the server"),
      Scripted.complete("Read to verify"),
      Scripted.tool_call("mode", "team", %{"action" => "mode", "mode" => "orchestrated"}),
      Scripted.complete("Server checked"),
      draft("next", "Check the client"),
      Scripted.complete("Ready to verify the client")
    ]

    with_team(ctx, script, fn %{app: app} = run ->
      await(app, ["enter"], &review?(&1, 1))

      finished =
        await(app, ["a", "enter"], fn state ->
          is_nil(state.modal) and not state.conversation.busy? and
            state.session_view.requests == 4 and is_nil(state.history[:dispatch])
        end)

      assert {:ok, %{"mode" => "orchestrated"}} = Team.roster(finished.session)
      next = await(app, [{:paste, "/plan edit Include client"}, "enter"], &review?(&1, 2))
      assert screen(next) =~ "Goal · Orchestrated"
      await(app, ["a"], &match?(%{stage: :confirm}, &1.modal))
      assert :ok = Team.mode(next.session, "swarm")

      reopened =
        await(app, ["enter"], fn state ->
          review?(state, 2) and state.modal.review.spec.mode == "swarm"
        end)

      assert screen(reopened) =~ "Goal · Swarm"
      assert {:error, :team_plan_not_approved} = TeamPlan.authorize(next.session)
      assert length(Scripted.requests(run.planner)) == 6
      assert Scripted.requests(run.member) == []
      await(app, ["esc"], &is_nil(&1.modal))

      redirected =
        await(app, [{:paste, "/team orchestrate"}, "enter"], fn state ->
          match?(%{spec: %{mode: "orchestrated"}}, state.session_view.team_review)
        end)

      assert {:error, :team_plan_not_approved} = TeamPlan.authorize(redirected.session)
      assert screen(await(app, ["f5"], &review?(&1, 2))) =~ "Goal · Orchestrated"
      assert :ok = Team.stop(next.session)
    end)
  end

  test "an interrupted turn leaves the saved assignments visible from F5", ctx do
    script = [
      draft("one", "Trace warm requests"),
      Scripted.delayed(60_000, Scripted.complete("This answer must not appear"))
    ]

    with_team(ctx, script, fn %{app: app} = run ->
      busy =
        await(app, ["enter"], &(&1.conversation.busy? and &1.session_view.plan_revision == 1))

      Session.cancel(busy.session)

      paused =
        await(app, [], fn state ->
          not state.conversation.busy? and
            match?(%{revision: 1, interrupted?: true}, state.session_view.team_review)
        end)

      assert paused.modal == nil
      opened = await(app, ["f5"], &review?(&1, 1))
      assert screen(opened) =~ "Trace warm requests"
      assert screen(opened) =~ "interrupted"
      refute screen(opened) =~ "This answer must not appear"
      assert {:error, :team_plan_not_approved} = TeamPlan.authorize(opened.session)
      assert Scripted.requests(run.member) == []
    end)
  end

  test "startup, a revised plan, approval, a real child session and return to solo", ctx do
    script = [
      draft("draft", "Trace warm requests"),
      Scripted.complete("Review the first draft"),
      draft("revise", "Trace both cold and warm requests"),
      Scripted.complete("Compare both paths"),
      Scripted.tool_call("assign", "team", %{
        "action" => "spawn",
        "name" => "timing",
        "task" => "Check the cold path"
      }),
      Scripted.tool_call("wait", "team", %{"action" => "wait", "until" => "idle"}),
      Scripted.tool_call("done", "todo", %{
        "action" => "update",
        "revision" => 2,
        "id" => "t2",
        "status" => "completed"
      }),
      Scripted.complete("Search latency verified")
    ]

    %{app: app, initial: initial} = run = launch(ctx, script, ["--swarm", "--prompt", @goal])

    try do
      assert initial.modal.kind == :team_setup
      assert initial.terminal.last_program_status == {:blocked, :question}
      assert initial.modal.defaults.mode == "swarm"
      assert screen(initial) =~ @goal
      assert screen(brief(app)) =~ "Draft plan"
      assert Scripted.requests(run.direct) == []
      assert Scripted.requests(run.planner) == []
      assert Scripted.requests(run.member) == []
      first = await(app, ["enter"], &review?(&1, 1))
      assert first.id != initial.id
      assert first.terminal.last_program_status == {:blocked, :permission}
      assert first.conversation.model == "planner:expert"
      assert SessionSummary.preview(Session.snapshot(first.session).entries) == @goal
      assert first.session_view.team_models.member == "peer:worker"
      assert {:error, :no_team} = Team.roster(first.session)
      assert {:error, :team_plan_not_approved} = TeamPlan.authorize(first.session)
      for text <- [@goal, @done, @scope, "Trace warm requests"], do: assert(screen(first) =~ text)

      closed = await(app, ["esc"], &is_nil(&1.modal))
      assert closed.id == first.id
      assert review?(await(app, ["f5"], &review?(&1, 1)), 1)
      second = await(app, ["r", {:paste, @change}, "enter"], &review?(&1, 2))
      assert screen(second) =~ "Trace both cold and warm requests"
      assert screen(second) =~ "Compare both paths"
      refute screen(second) =~ "Trace warm requests"
      assert Scripted.requests(run.member) == []
      planner_requests = Scripted.requests(run.planner)
      assert Enum.map(planner_requests, & &1.model) == List.duplicate("planner:expert", 4)
      [a, b, c, d] = planner_requests
      assert Enum.any?(a.entries, &String.contains?(&1.payload["text"] || "", @goal))
      assert Enum.any?(c.entries, &String.contains?(&1.payload["text"] || "", @change))

      for req <- [a, b, c, d] do
        tools = Enum.map(req.tools, &Tool.name/1)
        assert "todo" in tools
        assert Enum.all?(~w(team team_write subagents bash write edit), &(&1 not in tools))
      end

      confirm = await(app, ["a"], &match?(%{stage: :confirm}, &1.modal))
      assert screen(confirm) =~ "Approve & run"
      assert {:error, :no_team} = Team.roster(first.session)
      assert Scripted.requests(run.member) == []

      finished =
        await(app, ["enter"], fn state ->
          is_nil(state.modal) and not state.conversation.busy? and
            state.session_view.requests >= 8 and is_nil(state.history[:dispatch])
        end)

      assert :ok = TeamPlan.authorize(finished.session)
      assert finished.session_view.team_review == nil
      assert [%{"status" => "completed"}] = finished.session_view.plan
      assert length(Scripted.requests(run.planner)) == 8
      assert {:ok, %{"mode" => "swarm", "members" => [child]}} = Team.snapshot(finished.session)
      assert child["result"] == "Confirmed cache miss"
      assert child["session_id"] != finished.id
      assert [%{model: "peer:worker"}] = Scripted.requests(run.member)
      assert Scripted.requests(run.direct) == []
      solo = await(app, [{:paste, "/new"}, "enter"], &(&1.id != finished.id))
      refute "team" in Session.snapshot(solo.session).tools
      assert "subagents" in Session.snapshot(solo.session).tools
      assert solo.modal == nil
      assert solo.session_view.team_review == nil
    after
      GenServer.stop(app)
      Runtime.stop_sessions(ctx.runtime)
    end
  end
end
