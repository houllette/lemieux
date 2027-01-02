defmodule Lemieux.TUI.WorkflowCommandsTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport,
    only: [command: 2, key: 1, screen: 1, through_finish: 1, tui: 1, typed: 1]

  alias Lemieux.CLI.{Feedback, Options, Runtime}
  alias Lemieux.CLI.TUI, as: Host
  alias Lemieux.Extensions.{Planning, Workflow}
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.{Session, Tool, Transcript, TUI}
  alias Lemieux.TUI.{Screen, TranscriptPresentation}
  alias LemieuxTest.{GitFixture, SessionFixtures, Sync}

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  test "bare /plan starts discovery, keeps ordinary replies read-only and hands the agreed outcome to execution",
       ctx do
    brief = %{
      "goal" => "Find the right invoice",
      "success" => "Locate it by number",
      "constraints" => "No schema changes"
    }

    script = [
      Scripted.complete("What would you like to be easier?"),
      Scripted.tool_call("capture", "todo", %{"action" => "new", "tasks" => [], "brief" => brief}),
      Scripted.complete("Should we also match partial numbers?"),
      Scripted.complete("Invoice search"),
      Scripted.tool_call("propose", "todo", %{
        "action" => "set",
        "brief" => %{brief | "success" => "Exact matches only"},
        "tasks" => [%{"title" => "Check exact invoice lookup", "status" => "pending"}]
      }),
      Scripted.complete("Please review the draft."),
      Scripted.complete("Executed")
    ]

    {app, session, provider} = launch(ctx, script)
    enter(app, "/plan")
    await_turn(app, session, 1)
    assert typed(state(app)) == ""
    assert screen(state(app)) =~ "What would you like to be easier?"
    assert screen(state(app)) =~ "/plan end"
    assert [first] = Scripted.requests(provider)
    assert input(first) =~ "outcome"
    assert first.system =~ "one question"
    assert first.system =~ "vague agreement"
    assert first.system =~ "launch playbooks"
    assert {:ok, %{value: %{"phase" => "planning"}}} = Workflow.read(session)

    enter(app, "Find the right invoice by number without changing the schema")
    await_turn(app, session, 4)
    assert {:ok, %{value: %{"brief" => ^brief, "tasks" => []}}} = Planning.read(session)
    assert screen(state(app)) =~ "Goal: Find the right invoice"
    refute screen(state(app)) =~ "No tasks"
    refute screen(state(app)) =~ "0/0"
    enter(app, "/plan approve")
    :ok = Sync.state(app, &(screen(&1.user_state) =~ "No draft to approve"))

    enter(app, "Exact matches only")
    await_turn(app, session, 6)
    assert [_, _, _, label, reply, _] = Scripted.requests(provider)
    assert label.system =~ "short session label"
    assert reply.system =~ "one question"
    refute Enum.any?(reply.tools, &(Tool.name(&1) == "write"))
    refute screen(state(app)) =~ "Memory recall unavailable"
    refute screen(state(app)) =~ "Pending"

    entries = Session.snapshot(session).entries
    prompts = for %{type: :user} = entry <- entries, do: entry.id

    recalls =
      for %{
            type: :extension_state,
            payload: %{"namespace" => "continuity.recall", "value" => value}
          } <- entries,
          do: value

    assert length(recalls) >= 2

    for recall <- recalls do
      assert recall["trigger_id"] in prompts
      assert recall["reason"] == "workflow_restricted"
      assert recall["added_bytes"] == 0
    end

    ExRatatui.Runtime.inject_event(app, key("f5"))
    :ok = Sync.state(app, &match?(%{kind: :plan}, &1.user_state.modal))
    panel = screen(state(app))
    refute panel =~ "Pending"

    for text <- [
          "Find the right invoice",
          "Exact matches only",
          "No schema changes",
          "Check exact invoice lookup",
          "/plan approve",
          "/team"
        ],
        do: assert(panel =~ text)

    ExRatatui.Runtime.inject_event(app, key("esc"))

    enter(app, "/plan approve")
    await_turn(app, session, 7)

    assert {:ok, %{value: %{"phase" => "approved", "plan_revision" => 2}}} =
             Workflow.read(session)

    execute = List.last(Scripted.requests(provider))
    assert input(execute) =~ "Exact matches only"
    assert input(execute) =~ "No schema changes"
    assert Enum.any?(execute.tools, &(Tool.name(&1) == "write"))
  end

  test "show and leaving discovery do not run the agent or approve an earlier task list", ctx do
    {app, session, provider} =
      launch(ctx, [Scripted.complete("What would you like to accomplish?")])

    assert {:ok, _} = Planning.new(session, [%{"title" => "Old task", "status" => "pending"}])
    enter(app, "/plan show")
    :ok = Sync.state(app, &(screen(&1.user_state) =~ "/plan  Idle"))
    assert Scripted.requests(provider) == []
    assert [{:command, %{label: "/plan"}} | _] = state(app).lines
    refute {:you, "/plan show"} in state(app).lines
    enter(app, "/plan")
    await_turn(app, session, 1)
    enter(app, "/plan approve")
    :ok = Sync.state(app, &(screen(&1.user_state) =~ "No draft to approve"))
    enter(app, "/plan end")
    :ok = Sync.state(app, &(screen(&1.user_state) =~ "planning ended"))
    assert {:ok, %{value: %{"phase" => "idle"}}} = Workflow.read(session)
    assert length(Scripted.requests(provider)) == 1
  end

  test "show inspects a stranded topic and bare /plan picks up discovery from it", ctx do
    {app, session, provider} = launch(ctx, [Scripted.complete("What should I check first?")])
    assert {:ok, _} = Workflow.enter(session, "planning", %{"topic" => "Improve the search UI"})
    enter(app, "/plan show")
    :ok = Sync.state(app, &(screen(&1.user_state) =~ "/plan  Read-only planning"))
    assert screen(state(app)) =~ "Improve the search UI"
    assert screen(state(app)) =~ "/plan edit TOPIC"
    assert Scripted.requests(provider) == []

    enter(app, "/plan approve")
    :ok = Sync.state(app, &(screen(&1.user_state) =~ "No draft to approve"))
    assert Scripted.requests(provider) == []

    enter(app, "/plan")
    await_turn(app, session, 1)
    assert [request] = Scripted.requests(provider)
    assert input(request) =~ "Improve the search UI"
    assert request.system =~ "Plan only"
  end

  test "approval text after edit is feedback even if a draft exists", ctx do
    {app, session, provider} = launch(ctx, [Scripted.complete("Revising")])
    assert {:ok, _} = Workflow.enter(session, "planning")
    assert {:ok, _} = Planning.new(session, [%{"title" => "Check", "status" => "pending"}])

    enter(app, "/plan edit approve")
    await_turn(app, session, 1)

    assert {:ok, %{value: %{"phase" => "planning", "topic" => "approve"}}} =
             Workflow.read(session)

    assert [request] = Scripted.requests(provider)
    refute Enum.any?(request.tools, &(Tool.name(&1) == "write"))
  end

  test "drafting, inspecting and approving a solo plan reach the right turns", ctx do
    File.write!(Path.join(ctx.tmp_dir, "private.txt"), "unrequested file contents")

    script = [
      Scripted.tool_call("draft", "todo", %{
        "action" => "set",
        "tasks" => [%{"title" => "Check @private.txt", "status" => "pending"}]
      }),
      Scripted.complete("Draft ready"),
      Scripted.complete("Executed"),
      Scripted.complete("Retry plan")
    ]

    {app, session, provider} = launch(ctx, script)
    enter(app, "/plan Fix retries")
    await_turn(app, session, 2)
    assert screen(state(app)) =~ "Check @private.txt"
    assert {:ok, %{value: %{"phase" => "planning"}}} = Workflow.read(session)
    assert [draft, _] = Scripted.requests(provider)
    assert input(draft) =~ "Fix retries"
    refute Enum.any?(draft.tools, &(Tool.name(&1) == "write"))

    enter(app, "/plan")
    :ok = Sync.state(app, &(screen(&1.user_state) =~ "/plan  Read-only planning"))
    assert screen(state(app)) =~ "Plan revision 1"
    assert length(Scripted.requests(provider)) == 2

    enter(app, "/plan approve")
    await_turn(app, session, 4)

    assert {:ok, %{value: %{"phase" => "approved", "plan_revision" => 1}}} =
             Workflow.read(session)

    assert [_, _, execute, label] = Scripted.requests(provider)
    assert label.system =~ "short session label"
    assert input(execute) =~ "human-approved plan"
    refute input(execute) =~ "unrequested file contents"
    assert Enum.any?(execute.tools, &(Tool.name(&1) == "write"))
  end

  test "a missing edit or export argument is never a new plan topic", ctx do
    {app, session, provider} = launch(ctx, [Scripted.complete("unexpected")])
    before = Workflow.read(session)

    for {verb, usage} <- [{"edit", "/plan edit TEXT"}, {"export", "/plan export PATH"}] do
      enter(app, "/plan #{verb}")

      :ok =
        Sync.state(
          app,
          &(screen(&1.user_state) =~ usage or &1.user_state.session_view.requests > 0)
        )

      assert Scripted.requests(provider) == []
      assert Workflow.read(session) == before
      assert screen(state(app)) =~ usage
    end
  end

  test "end only exits the requested workflow and leaves other restrictions in place", ctx do
    {app, session, provider} = launch(ctx, [Scripted.complete("unexpected")])

    for {phase, line, explanation} <- [
          {"planning", "/review end", "No active review"},
          {"review", "/plan end", "No active plan"}
        ] do
      assert {:ok, _} = Workflow.enter(session, phase)
      before = Workflow.read(session)
      enter(app, line)
      :ok = Sync.state(app, &(not Map.has_key?(&1.user_state.history, :dispatch)))
      assert Workflow.read(session) == before
      assert screen(state(app)) =~ explanation
    end

    enter(app, "/review end")
    :ok = Sync.state(app, &(screen(&1.user_state) =~ "/review  Ended"))
    assert {:ok, %{value: %{"phase" => "idle"}}} = Workflow.read(session)
    assert Scripted.requests(provider) == []
  end

  test "an empty review leaves the workflow and provider alone and explains the available targets",
       ctx do
    GitFixture.git(ctx.tmp_dir, ["init", "-q"])
    GitFixture.git(ctx.tmp_dir, ["commit", "--allow-empty", "-qm", "seed"])
    File.write!(Path.join(ctx.tmp_dir, "new.txt"), "untracked")
    {app, session, provider} = launch(ctx, [Scripted.complete("unexpected")])
    before = Workflow.read(session)

    for {target, message} <- [
          {"working", "No working changes"},
          {"staged", "No staged changes"},
          {"range HEAD..HEAD", "No changes in range"},
          {"range bad", "/review range BASE..HEAD"},
          {"commit absent", "Unknown commit"},
          {"oops", "/review working"},
          {"report", "No review report"}
        ] do
      enter(app, "/review #{target}")

      :ok =
        Sync.state(
          app,
          &(screen(&1.user_state) =~ message or &1.user_state.session_view.requests > 0)
        )

      assert Scripted.requests(provider) == []
      assert Workflow.read(session) == before
      assert screen(state(app)) =~ message
    end
  end

  test "review uses the same deferred prompt path with literal diff content", ctx do
    GitFixture.git(ctx.tmp_dir, ["init", "-q"])
    path = Path.join(ctx.tmp_dir, "file")
    File.write!(path, "before\n")
    GitFixture.git(ctx.tmp_dir, ["add", "file"])
    GitFixture.git(ctx.tmp_dir, ["commit", "-qm", "seed"])
    File.write!(path, "after @private.txt\n")
    File.write!(Path.join(ctx.tmp_dir, "private.txt"), "unrequested file contents")
    answer = JSON.encode!(%{"summary" => "Looks good", "findings" => []})
    {app, session, provider} = launch(ctx, [Scripted.complete(answer)])
    enter(app, "/review")
    assert %{kind: :inspector} = state(app).modal
    assert Scripted.requests(provider) == []
    assert {:ok, %{value: phase}} = Workflow.read(session)
    refute phase["phase"] == "review"
    enter(app, "")
    await_turn(app, session, 1)
    assert [request] = Scripted.requests(provider)
    assert input(request) =~ "+after @private.txt"
    refute input(request) =~ "unrequested file contents"
    assert request.system =~ "Review only"

    live = state(app)
    assert screen(live) =~ "0 findings"
    assert screen(live) =~ "/review report"
    refute screen(live) =~ ~s("findings":)
    entries = Session.snapshot(session).entries
    assert {:ok, ^answer} = Transcript.latest_assistant_text(entries)
    replay = TranscriptPresentation.lines(entries, %{theme: Screen.theme(live), width: 80})

    assert {:command, %{label: "Review", value: value} = receipt} =
             List.keyfind(replay, :command, 0)

    assert value =~ "0 findings"
    assert {:command, receipt} in live.lines
    refute {:model, answer} in replay
    [anchor | _] = Feedback.anchors(%{entries: entries})
    assert anchor.id == Enum.find(entries, &(&1.type == :assistant)).id
    assert anchor.label =~ "Review · Looks good"
    refute anchor.label =~ "findings"
    raw_entries = Enum.reject(entries, &(&1.type == :extension_state))
    assert hd(Feedback.anchors(%{entries: raw_entries})).label =~ ~s("findings":)

    enter(app, "/review report")
    :ok = Sync.state(app, &match?(%{kind: :inspector}, &1.user_state.modal))
    assert screen(state(app)) =~ "Looks good"
    assert screen(state(app)) =~ "Model reported"
    assert screen(state(app)) =~ "0 findings"
    assert [^request] = Scripted.requests(provider)
  end

  test "queued approval cannot execute a solo plan the person has not seen", ctx do
    harness = Harness.new(tools: []) |> Planning.apply([]) |> Workflow.apply([])
    {session, provider} = SessionFixtures.start_session(ctx, [], harness: harness)
    assert {:ok, _} = Workflow.enter(session, "planning", %{"discovery" => true})
    assert {:ok, _} = Planning.new(session, [%{"title" => "Check", "status" => "pending"}])
    initial = tui(session: session, id: Session.id(session), cwd: ctx.tmp_dir)
    staged = put_in(initial.history.queued, ["/plan approve"])
    assert {:noreply, held} = TUI.handle_info(:continue_queued, staged)
    assert held.history.queued == []
    assert is_nil(held.history[:dispatch])
    assert screen(held) =~ "Review the draft"
    assert {:ok, %{value: %{"phase" => "planning"}}} = Workflow.read(session)
    assert Scripted.requests(provider) == []
  end

  test "a queued follow-up waits for the planning prompt and its answer", ctx do
    harness = Harness.new(tools: []) |> Planning.apply([]) |> Workflow.apply([])
    script = [Scripted.complete("Draft ready"), Scripted.complete("More detail")]
    {session, provider} = SessionFixtures.start_session(ctx, script, harness: harness)
    initial = tui(session: session, id: Session.id(session), cwd: ctx.tmp_dir)
    staged = put_in(initial.history.queued, ["/plan Fix retries", "Explain the tradeoffs"])
    assert {:noreply, waiting} = TUI.handle_info(:continue_queued, staged)
    assert waiting.history.queued == ["Explain the tradeoffs"]
    assert Scripted.requests(provider) == []
    {:workflow, task} = waiting.history.dispatch.waiting
    ref = task.ref
    assert_receive {^ref, {:send_prompt, _, _}} = reply
    assert {:noreply, running} = TUI.handle_info(reply, waiting)
    finished = running |> through_finish() |> through_finish()
    assert finished.history.queued == []
    assert [draft, followup] = Scripted.requests(provider)
    assert input(draft) =~ "Fix retries"
    refute input(draft) =~ "Explain the tradeoffs"
    assert input(followup) =~ "Explain the tradeoffs"
  end

  test "a late planning prompt cannot run in a replacement session", ctx do
    harness = Harness.new(tools: []) |> Planning.apply([]) |> Workflow.apply([])
    {session, _} = SessionFixtures.start_session(ctx, [], harness: harness)
    {replacement, provider} = SessionFixtures.start_session(ctx, [], harness: harness)
    initial = tui(session: session, id: Session.id(session), cwd: ctx.tmp_dir)
    waiting = command(initial, "/plan Fix retries")
    {:workflow, task} = waiting.history.dispatch.waiting
    ref = task.ref
    assert_receive {^ref, {:send_prompt, _, _}} = reply
    switched = %{waiting | session: replacement, id: Session.id(replacement)}
    assert {:noreply, dropped} = TUI.handle_info(reply, switched)
    refute dropped.conversation.busy?
    assert is_nil(dropped.history[:dispatch])
    assert Scripted.requests(provider) == []
  end

  test "the CLI rebuilds a solo brief and its planning instructions on a cold resume", ctx do
    {_, session, _} = launch(ctx, [])

    brief = %{
      "goal" => "Find an invoice after restart",
      "success" => "Exact number",
      "constraints" => "Offline"
    }

    assert {:ok, _} = Workflow.enter(session, "planning", %{"discovery" => true})

    assert {:ok, _} =
             Planning.replace(session, %{"action" => "new", "brief" => brief, "tasks" => []})

    id = Session.id(session)
    :ok = stop_supervised(TUI)
    Runtime.stop_sessions(ctx.runtime)

    {app, resumed, provider} =
      launch(ctx, [Scripted.complete("What about refunds?")], ["--resume", id])

    assert Session.id(resumed) == id
    assert screen(state(app)) =~ "/plan end"
    enter(app, "What else should we decide?")
    await_turn(app, resumed, 1)
    assert [request] = Scripted.requests(provider)
    assert input(request) =~ brief["goal"]
    assert Enum.count(request.tools, &(Tool.name(&1) == "todo")) == 1
    assert request.system =~ "one question"
    refute Enum.any?(request.tools, &(Tool.name(&1) == "write"))
  end

  defp launch(ctx, script, flags \\ []) do
    provider = Scripted.new(script)
    args = ["--config", "none", "--no-sandbox", "--model", "test:base" | flags]
    {:ok, options} = Options.parse(args, command: :tui)
    tasks = Lemieux.Supervisor.task_supervisor(ctx.runtime)

    opts = [
      provider: provider,
      supervisor: ctx.runtime,
      store: ctx.store,
      interactive?: true,
      cwd: ctx.tmp_dir,
      state_dir: nil
    ]

    start = fn app ->
      {:ok, session, ready} = Host.prepare_start(options, opts, app, tasks)
      {:ok, session, Keyword.merge(ready, first_run: nil, history_file: nil)}
    end

    app =
      start_supervised!(
        {TUI, test_mode: {80, 24}, name: nil, start_async: start, task_supervisor: tasks}
      )

    :ok = Sync.state(app, &(&1.user_state.resume.startup_status == :ready))
    session = state(app).session
    :ok = Session.subscribe(session, self())
    {app, session, provider}
  end

  defp enter(app, text) do
    Enum.each(String.graphemes(text) ++ ["enter"], &ExRatatui.Runtime.inject_event(app, key(&1)))
  end

  defp state(app), do: :sys.get_state(app).user_state

  defp await_turn(app, session, requests) do
    SessionFixtures.await_stop(session)

    :ok =
      Sync.state(app, fn %{user_state: state} ->
        state.session_view.requests == requests and not state.conversation.busy?
      end)
  end

  defp input(request) do
    for %{type: :user, payload: payload} <- request.entries, into: "", do: payload["text"]
  end
end
