defmodule Lemieux.Agent.Team.CancelledBudgetTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Clock.Manual
  alias Lemieux.JobBudget
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  defp held(parent, names) do
    test = self()

    hold = fn _request ->
      send(test, {:waiting, self()})
      Process.sleep(:timer.minutes(1))
      Scripted.error(:unanswered)
    end

    provider = Scripted.new(List.duplicate(hold, length(names)), estimated_cost_usd: 0.25)

    for name <- names do
      task = %{"action" => "spawn", "name" => name, "task" => "Investigate"}

      assert {:ok, %{"session_id" => id}} =
               Team.command(parent, task, providers: %{"researcher" => provider})

      assert_receive {:waiting, worker}
      {id, Process.monitor(worker)}
    end
  end

  defp recorded(parent) do
    assert {:ok, %{value: value}} = Session.document(parent, JobBudget.namespace())
    value
  end

  test "the lead's time limit drains a busy teammate and preserves its attempt", ctx do
    clock = start_supervised!({Manual, now: 0})

    {parent, _} =
      SessionFixtures.start_session(ctx, [],
        cwd: ctx.tmp_dir,
        clock: clock,
        time_limit_at_ms: 90_000,
        job_limits: [max_requests: 2]
      )

    [{_, ref}] = held(parent, ["reviewer"])
    assert {:ok, server} = Team.lookup(ctx.runtime, Session.id(parent))
    coordinator = Process.monitor(server)
    assert %{"requests" => 1, "active" => 1} = recorded(parent)
    Manual.advance(clock, 90_000, settle: parent)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert_receive {:DOWN, ^coordinator, :process, ^server, :normal}
    assert %{"requests" => 1, "active" => 0, "unmeasured" => 1} = recorded(parent)
    assert {:error, :deadline_exceeded} = Session.await(parent, "continue")
    SessionFixtures.stop(ctx, parent)
  end

  test "cancellation keeps a known request count and unknown cost across resume", ctx do
    {parent, provider} =
      SessionFixtures.start_session(ctx, [Scripted.complete("last request")],
        cwd: ctx.tmp_dir,
        estimated_cost_usd: 0.25
      )

    [{id, ref}] = held(parent, ["qa"])
    assert %{"requests" => 1, "active" => 1, "reserved_usd" => 0.25} = recorded(parent)
    assert :ok = Team.cancel_member(parent, "qa", id)
    assert_receive {:DOWN, ^ref, :process, _, _}

    assert %{job: %{requests: 1, active: 0, spent_usd: nil, unmeasured: 1}} =
             Session.budget(parent)

    assert %{
             "requests" => 1,
             "active" => 0,
             "reserved_usd" => +0.0,
             "spent_usd" => nil,
             "unmeasured" => 1
           } = recorded(parent)

    assert :ok = Team.stop(parent)
    lead = SessionFixtures.stop(ctx, parent)
    opts = [cwd: ctx.tmp_dir, provider: provider]

    {bounded, _} = SessionFixtures.resume(ctx, lead, opts ++ [job_limits: [max_cost_usd: 1]])
    assert {:ok, %{stop_reason: {:budget, %{kind: :cost}}}} = Session.await(bounded, "blocked")
    SessionFixtures.stop(ctx, bounded)

    {resumed, _} = SessionFixtures.resume(ctx, lead, opts ++ [job_limits: [max_requests: 2]])
    assert {:ok, %{text: "last request"}} = Session.await(resumed, "allowed")
    assert {:ok, %{stop_reason: {:budget, %{kind: :requests}}}} = Session.await(resumed, "again")
    assert [_] = Scripted.requests(provider)
  end

  test "releasing a member preserves a sibling's reservation until the team stops", ctx do
    {parent, _} =
      SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir, job_limits: [max_requests: 2])

    [{id, first}, {_, second}] = held(parent, ["one", "two"])
    assert :ok = Team.cancel_member(parent, "one", id)
    assert_receive {:DOWN, ^first, :process, _, _}
    assert %{"active" => 1, "reserved_usd" => 0.25, "unmeasured" => 1} = recorded(parent)
    assert :ok = Team.stop(parent)
    assert_receive {:DOWN, ^second, :process, _, _}
    assert %{"active" => 0, "requests" => 2, "unmeasured" => 2} = recorded(parent)
  end

  test "a host-owned ledger remains external after cancellation", ctx do
    budget = start_supervised!({JobBudget, max_requests: 1})
    {parent, _} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir, job_budget: budget)
    [{_, ref}] = held(parent, ["qa"])
    assert :ok = Team.stop(parent)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert %{requests: 1, active: 0, unmeasured: 1} = JobBudget.snapshot(budget)
    assert is_nil(recorded(parent))
  end
end
