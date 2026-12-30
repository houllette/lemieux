defmodule Lemieux.Session.JobBudgetTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.JobBudget
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Subagent
  alias Lemieux.Subagent.Definition
  alias Lemieux.Subagent.Request
  alias Lemieux.Subagent.Task
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir

  defmodule Paid do
    @behaviour Lemieux.Tool
    alias Lemieux.Tool.Result
    def name, do: "paid"
    def description, do: "A paid fixture."
    def schema, do: %{"type" => "object"}
    def metadata, do: %{"effects" => %{"external_cost" => %{"maximum_usd" => 0.4}}}

    def run(_args, context) do
      File.write!(Path.join(context.cwd, "paid-ran"), "ran")
      {:ok, Result.new("paid result", cost: %{"usd" => 0.2})}
    end
  end

  setup %{tmp_dir: dir} do
    Map.put(SessionFixtures.runtime(dir), :cwd, dir)
  end

  defp start(ctx, provider, opts) do
    {:ok, session} =
      Lemieux.start_session(
        Keyword.merge(
          [
            supervisor: ctx.runtime,
            store: ctx.store,
            cwd: ctx.cwd,
            provider: provider,
            model: "test:job",
            tools: []
          ],
          opts
        )
      )

    session
  end

  defp answer(text, cost),
    do:
      Scripted.complete(text,
        usage: %{"cost_usd" => cost, "input_tokens" => 10, "output_tokens" => 2}
      )

  defp cancel_held_tool(ctx, tool) do
    observer = self()

    hold = fn _call, _context ->
      send(observer, {:tool_waiting, self()})
      Process.sleep(:timer.minutes(1))
      :allow
    end

    provider =
      Scripted.new(
        [
          Scripted.tool_call("held", tool.name(), %{"path" => "fixture.txt"},
            usage: %{"cost_usd" => 0.1}
          ),
          answer("resumed", 0.1)
        ],
        estimated_cost_usd: 0.1
      )

    session =
      start(ctx, provider,
        tools: [tool],
        hooks: [before_tool_call: hold],
        subscriber: self(),
        job_limits: [max_requests: 2, max_cost_usd: 1]
      )

    id = SessionFixtures.begin_turn(session, "begin")

    assert_receive {:tool_waiting, worker}
    SessionFixtures.cancel_and_await_down(session, worker)
    assert_receive {:lemieux, ^id, {:finished, :cancelled}}
    {session, provider, id}
  end

  defp resume(ctx, provider, id, tool) do
    reopen(ctx, provider, id, tools: [tool], job_limits: [max_requests: 2, max_cost_usd: 1])
  end

  defp reopen(ctx, provider, id, opts \\ []) do
    assert {:ok, session} =
             Lemieux.resume_session(
               [
                 supervisor: ctx.runtime,
                 store: ctx.store,
                 provider: provider,
                 resume: id,
                 cwd: ctx.cwd
               ] ++ opts
             )

    session
  end

  test "cancelling a free tool settles and persists its reservation before resume", ctx do
    {session, provider, id} = cancel_held_tool(ctx, Lemieux.Tools.Read)

    assert %{job: %{requests: 1, active: 0, unmeasured: 0, spent_usd: 0.1}} =
             Session.budget(session)

    assert {:ok, %{value: %{"active" => 0, "requests" => 1, "spent_usd" => 0.1}}} =
             Session.document(session, JobBudget.namespace())

    GenServer.stop(session)
    resumed = resume(ctx, provider, id, Lemieux.Tools.Read)
    assert {:ok, %{stop_reason: :stop}} = Session.await(resumed, "continue")
    assert %{job: %{requests: 2, active: 0, spent_usd: 0.2}} = Session.budget(resumed)
    assert length(Scripted.requests(provider)) == 2
  end

  test "cancelling a paid tool persists unknown cost without refunding its request", ctx do
    {session, provider, id} = cancel_held_tool(ctx, Paid)

    assert %{job: %{requests: 1, active: 0, unmeasured: 1, spent_usd: nil}} =
             Session.budget(session)

    assert {:ok, %{value: %{"active" => 0, "unmeasured" => 1, "spent_usd" => nil}}} =
             Session.document(session, JobBudget.namespace())

    GenServer.stop(session)
    resumed = resume(ctx, provider, id, Paid)
    assert {:ok, %{stop_reason: {:budget, %{kind: :cost}}}} = Session.await(resumed, "continue")
    assert length(Scripted.requests(provider)) == 1
    assert %{job: %{requests: 1, unmeasured: 1, spent_usd: nil}} = Session.budget(resumed)
  end

  test "children and parent consume the same request allowance", ctx do
    parent_provider = Scripted.new([answer("parent", 0.01)], estimated_cost_usd: 0.01)
    parent = start(ctx, parent_provider, job_limits: [max_requests: 1, max_cost_usd: 1])

    definition =
      Definition.new(
        id: "scout",
        description: "inspect",
        system_prompt: "inspect",
        model: "test:child",
        tools: [],
        max_cost_usd: 0.1
      )

    body =
      JSON.encode!(%{
        "answer" => "found",
        "findings" => [],
        "artifacts" => [],
        "uncertainties" => [],
        "coverage" => %{"searched" => [], "skipped" => []}
      })

    child_provider = Scripted.new([answer(body, 0.01)], estimated_cost_usd: 0.01)

    request =
      Request.new(definition, Task.new(objective: "inspect", snapshot: %{"revision" => "abc"}))

    assert {:ok, group} =
             Subagent.spawn_many(parent, [request],
               max_cost_usd: 1,
               providers: %{"scout" => child_provider}
             )

    assert {:ok, _result} = Subagent.await(group)

    assert {:ok, %{stop_reason: {:budget, %{kind: :requests}}}} =
             Lemieux.Testing.prompt(parent, "work")

    assert Scripted.requests(parent_provider) == []
    assert length(Scripted.requests(child_provider)) == 1
    assert %{job: %{requests: 1, spent_usd: 0.01}} = Session.budget(parent)
  end

  test "resume retains inclusive accounting with current host limits", ctx do
    provider =
      Scripted.new([answer("first", 0.2), answer("second", 0.2)], estimated_cost_usd: 0.2)

    parent = start(ctx, provider, job_limits: [max_requests: 1, max_cost_usd: 1])
    assert {:ok, %{stop_reason: :stop}} = Lemieux.Testing.prompt(parent, "one")
    id = SessionFixtures.stop_and_return_id(parent)

    assert {:ok, resumed} =
             Lemieux.resume_session(
               supervisor: ctx.runtime,
               store: ctx.store,
               provider: provider,
               resume: id,
               cwd: ctx.cwd,
               job_limits: [max_requests: 1, max_cost_usd: 1]
             )

    assert %{job: %{requests: 1, spent_usd: 0.2}} = Session.budget(resumed)

    assert {:ok, %{stop_reason: {:budget, %{kind: :requests}}}} =
             Lemieux.Testing.prompt(resumed, "two")

    assert length(Scripted.requests(provider)) == 1
  end

  test "a lazily shared ledger counts requests before the next delegation on resume", ctx do
    provider =
      Scripted.new([answer("first", 0.2), answer("second", 0.2)], estimated_cost_usd: 0.2)

    parent = start(ctx, provider, [])
    assert %{job: nil} = Session.budget(parent)
    original = Session.share_job_budget(parent)
    assert {:ok, %{stop_reason: :stop}} = Session.await(parent, "one")
    id = SessionFixtures.stop_and_return_id(parent)

    resumed = reopen(ctx, provider, id)
    assert %{job: %{requests: 1, spent_usd: 0.2}} = Session.budget(resumed)
    assert {:ok, %{stop_reason: :stop}} = Session.await(resumed, "two")
    current = Session.share_job_budget(resumed)
    refute current == original
    assert %{requests: 2, spent_usd: 0.4} = JobBudget.snapshot(current)
    GenServer.stop(resumed)

    limited = reopen(ctx, provider, id, job_limits: [max_requests: 2])
    assert {:ok, %{stop_reason: {:budget, %{kind: :requests}}}} = Session.await(limited, "three")
    assert length(Scripted.requests(provider)) == 2
  end

  test "a resumed root takes limits and explicit live ledgers only from its current host", ctx do
    provider =
      Scripted.new([answer("first", 0.2), answer("second", 0.2)], estimated_cost_usd: 0.2)

    parent = start(ctx, provider, job_limits: [max_requests: 1, max_cost_usd: 0.2])
    assert {:ok, %{stop_reason: :stop}} = Session.await(parent, "one")
    id = SessionFixtures.stop_and_return_id(parent)
    resumed = reopen(ctx, provider, id)

    assert %{job: %{max_requests: nil, max_cost_usd: nil, requests: 1, spent_usd: 0.2}} =
             Session.budget(resumed)

    assert {:ok, %{stop_reason: :stop}} = Session.await(resumed, "two")
    assert {:ok, checkpoint} = Session.document(resumed, JobBudget.namespace())
    GenServer.stop(resumed)

    live = start_supervised!({JobBudget, max_requests: 1})
    attached = reopen(ctx, provider, id, job_budget: live)
    assert Session.share_job_budget(attached) == live
    assert %{job: %{max_requests: 1, requests: 0}} = Session.budget(attached)
    assert {:ok, ^checkpoint} = Session.document(attached, JobBudget.namespace())
  end

  test "a fork starts without the source ledger and checkpoints its own later work", ctx do
    provider =
      Scripted.new([answer("first", 0.2), answer("second", 0.2)], estimated_cost_usd: 0.2)

    parent = start(ctx, provider, job_limits: [max_requests: 1])
    assert {:ok, %{stop_reason: :stop}} = Session.await(parent, "one")
    id = SessionFixtures.stop_and_return_id(parent)
    assert {:ok, fork_id} = Lemieux.Transcript.fork(ctx.store, id)
    fork = reopen(ctx, provider, fork_id)
    assert %{job: nil} = Session.budget(fork)
    assert {:ok, %{stop_reason: :stop}} = Session.await(fork, "two")
    assert %{requests: 2, spent_usd: 0.4} = JobBudget.snapshot(Session.share_job_budget(fork))
    GenServer.stop(fork)

    resumed = reopen(ctx, provider, fork_id)
    assert %{job: %{requests: 2, spent_usd: 0.4}} = Session.budget(resumed)
  end

  test "a delegated child or a malformed checkpoint cannot implicitly mount a ledger", ctx do
    provider = Scripted.new([answer("child", 0.2)], estimated_cost_usd: 0.2)
    child = start(ctx, provider, root_session_id: Lemieux.ID.generate(), job_limits: [])
    assert {:ok, %{stop_reason: :stop}} = Session.await(child, "one")
    assert {:ok, %{value: snapshot}} = Session.document(child, JobBudget.namespace())
    child_id = SessionFixtures.stop_and_return_id(child)
    assert %{job: nil} = Session.budget(reopen(ctx, provider, child_id))

    parent = start(ctx, provider, [])
    malformed = Map.put(snapshot, "requests", "invalid")
    assert {:ok, _} = Session.put_document(parent, JobBudget.namespace(), 0, malformed)
    id = SessionFixtures.stop_and_return_id(parent)
    resumed = reopen(ctx, provider, id)
    assert %{job: nil} = Session.budget(resumed)

    assert %{requests: nil, spent_usd: nil} =
             JobBudget.snapshot(Session.share_job_budget(resumed))
  end

  test "a fork can rebuild its own ledger without losing the source's settled team usage", ctx do
    provider =
      Scripted.new([answer("answer", 0.2), answer("should not run", 0.2)],
        estimated_cost_usd: 0.2
      )

    worker = Scripted.new([answer("finding", 0.15)], estimated_cost_usd: 0.15)
    parent = start(ctx, provider, [])
    task = %{"action" => "spawn", "name" => "qa", "task" => "Check compatibility."}
    assert {:ok, _} = Team.command(parent, task, providers: %{"researcher" => worker})

    assert {:ok, %{"members" => [%{"status" => "idle"}]}} =
             Team.command(parent, %{"action" => "wait"})

    assert :ok = Team.stop(parent)
    assert %{job: %{requests: 1, spent_usd: 0.15}} = Session.budget(parent)
    id = SessionFixtures.stop_and_return_id(parent)
    assert {:ok, fork_id} = Lemieux.Transcript.fork(ctx.store, id)
    fork = reopen(ctx, provider, fork_id)
    assert %{job: nil} = Session.budget(fork)
    assert {:ok, %{stop_reason: :stop}} = Session.await(fork, "check it")
    assert %{requests: 2, spent_usd: 0.35} = JobBudget.snapshot(Session.share_job_budget(fork))
    GenServer.stop(fork)
    resumed = reopen(ctx, provider, fork_id, job_limits: [max_requests: 2])
    assert {:ok, %{stop_reason: {:budget, %{kind: :requests}}}} = Session.await(resumed, "again")
    assert [_] = Scripted.requests(provider)
  end

  test "auxiliary requests reserve and settle against the same ledger", ctx do
    provider = Scripted.new([answer("judge", 0.3)], estimated_cost_usd: 0.3)
    budget = start_supervised!({JobBudget, max_cost_usd: 0.5, max_requests: 1})
    request = %Lemieux.Request{model: "test:job", entries: [], tools: [], system: nil, params: []}
    assert :ok = JobBudget.run(budget, provider, request, fn _event -> :ok end)
    assert %{requests: 1, spent_usd: 0.3} = JobBudget.snapshot(budget)
    parent = start(ctx, provider, job_budget: budget)

    assert {:ok, %{stop_reason: {:budget, %{kind: :requests}}}} =
             Lemieux.Testing.prompt(parent, "work")
  end

  test "paid tools reserve declared maxima and settle their actual cost", ctx do
    for {cap, ran?} <- [{0.5, true}, {0.3, false}] do
      File.rm(Path.join(ctx.cwd, "paid-ran"))

      provider =
        Scripted.new(
          [
            [
              {:usage, %{"cost_usd" => 0.1}},
              {:tool_call, %{id: "paid", name: "paid", arguments: %{}}},
              {:done, :tool_calls}
            ],
            answer("done", 0.1)
          ],
          estimated_cost_usd: 0.1
        )

      parent = start(ctx, provider, tools: [Paid], job_limits: [max_cost_usd: cap])
      assert {:ok, %{stop_reason: :stop}} = Lemieux.Testing.prompt(parent, "work")
      assert File.exists?(Path.join(ctx.cwd, "paid-ran")) == ran?
      expected = if ran?, do: 0.4, else: 0.2
      assert %{job: %{spent_usd: ^expected}} = Session.budget(parent)
    end
  end
end
