defmodule Lemieux.Subagent.LimitsTest do
  use ExUnit.Case, async: true

  alias Lemieux.Clock.Manual
  alias Lemieux.ProviderLimiter
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Subagent
  alias Lemieux.Subagent.Admission
  alias Lemieux.Subagent.Definition
  alias Lemieux.Subagent.Request
  alias Lemieux.Supervisor, as: Sup
  alias LemieuxTest.Sync

  @moduletag :tmp_dir
  setup ctx do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Sup, name: runtime, provider_limiter: [max_concurrency: 1]})
    store = Store.JSONL.new(ctx.tmp_dir)

    opts = [
      supervisor: runtime,
      provider: Scripted.new([]),
      store: store,
      tools: [],
      model: "test:parent",
      cwd: ctx.tmp_dir,
      subscriber: self()
    ]

    %{
      runtime: runtime,
      store: store,
      opts: opts,
      clock: Manual.new(),
      admission: Sup.subagent_admission(runtime)
    }
  end

  defp req(opts) do
    definition =
      Definition.new(
        Keyword.merge(
          [
            id: "scout",
            model: "test:scout",
            tools: [Lemieux.Tools.Read],
            description: "Scout",
            system_prompt: "Investigate",
            progress_interval: 100,
            timeout: 150
          ],
          opts
        )
      )

    task = Subagent.Task.new(objective: "Investigate", snapshot: %{"revision" => "fixture"})
    Request.new(definition, task)
  end

  defp response(text),
    do:
      Scripted.complete(text,
        usage: %{"input_tokens" => 100, "output_tokens" => 5, "cost_usd" => 0.01}
      )

  defp eval_scout(ctx, opts \\ []) do
    owner = self()

    service = fn tag, text ->
      fn _ ->
        send(owner, {tag, self()})

        receive do
          :finish -> response(text)
        after
          60_000 -> raise "fixture not released"
        end
      end
    end

    provider =
      Scripted.new(
        [
          service.(:working, ~s({"answer":"ok"})),
          service.(:judging, ~s({"verdict":"progressing","reason":"active"}))
        ],
        estimated_cost_usd: 0.01
      )

    {child, opts} = Keyword.pop(opts, :child, max_cost_usd: 0.01, max_requests: 1)
    {:ok, parent} = Lemieux.start_session(Keyword.merge(ctx.opts, opts))

    {:ok, ref} =
      Subagent.spawn_many(parent, [req(child)],
        max_cost_usd: 0.1,
        max_requests: 10,
        providers: %{"scout" => provider},
        clock: ctx.clock,
        timeout: 2000
      )

    {:ok, group} = Subagent.group(ref)
    assert_receive {:working, worker}
    Manual.advance(ctx.clock, 100, settle: group)
    %{parent: parent, worker: worker, ref: ref, group: group, provider: provider}
  end

  test "an in-flight worker consumes the last child request or dollar before the judge", ctx do
    for cap <- [[max_cost_usd: 0.01], [max_requests: 1]] do
      run = eval_scout(ctx, child: cap)

      assert_receive {:lemieux, _,
                      {:subagent, _, {:child_assessed, %{"by" => "error", "note" => note}}}}

      assert note =~ "child_budget"
      send(run.worker, :finish)
      assert {:ok, %{status: :ok, usage: %{"cost_usd" => 0.01}}} = Subagent.await(run.ref, 5000)
      assert length(Scripted.requests(run.provider)) == 1
      root = Admission.snapshot(ctx.admission).roots[Session.id(run.parent)]
      assert root.spent_requests == 1
      assert root.spent_micros == 10_000
      GenServer.stop(run.parent)
    end
  end

  test "a job limit covers a judge even when the child has room", ctx do
    run = eval_scout(ctx, job_limits: [max_requests: 1], child: [max_requests: 2])

    assert_receive {:lemieux, _,
                    {:subagent, _, {:child_assessed, %{"by" => "error", "note" => note}}}}

    assert note =~ "job_budget"
    send(run.worker, :finish)
    assert {:ok, %{status: :ok}} = Subagent.await(run.ref, 5000)
    assert length(Scripted.requests(run.provider)) == 1
    assert Session.budget(run.parent).job.requests == 1
  end

  test "a queued judge shares the provider limiter and cannot delay timeout", ctx do
    run = eval_scout(ctx, child: [max_requests: 3])
    limiter = Sup.provider_limiter(ctx.runtime)

    Sync.state(limiter, fn state ->
      Enum.any?(state.monitors, fn {_, value} -> match?({:queued, _, _}, value) end)
    end)

    assert [%{active: 1, queued: 1}] = Map.values(ProviderLimiter.snapshot(limiter).buckets)
    assert length(Scripted.requests(run.provider)) == 1
    Manual.advance(ctx.clock, 50, settle: run.group)
    assert {:ok, %{status: :timeout}} = Subagent.await(run.ref, 5000)
    assert length(Scripted.requests(run.provider)) == 1

    assert Enum.all?(ProviderLimiter.snapshot(limiter).buckets, fn {_, b} ->
             b.active == 0 and b.queued == 0
           end)
  end

  test "an active judge is stopped and its charge remains unknown at the child deadline", ctx do
    run =
      eval_scout(ctx,
        provider_limiter: nil,
        child: [max_requests: 2],
        job_limits: [max_requests: 2]
      )

    assert_receive {:judging, judge}
    dead = Process.monitor(judge)
    Manual.advance(ctx.clock, 50, settle: run.group)
    assert_receive {:DOWN, ^dead, :process, ^judge, _}
    assert {:ok, %{status: :timeout, usage: %{"cost_usd" => nil}}} = Subagent.await(run.ref, 5000)
    assert %{active: 0, requests: 2, unmeasured: 2} = Session.budget(run.parent).job
    assert Admission.snapshot(ctx.admission).roots[Session.id(run.parent)].spent_requests == 2
  end

  test "a worker completing first collects the judge without marking its unfinished call free",
       ctx do
    run =
      eval_scout(ctx,
        provider_limiter: nil,
        child: [max_requests: 2],
        job_limits: [max_requests: 2]
      )

    assert_receive {:judging, judge}
    dead = Process.monitor(judge)
    send(run.worker, :finish)
    assert {:ok, %{status: :ok, usage: %{"cost_usd" => nil}}} = Subagent.await(run.ref, 5000)
    assert_receive {:DOWN, ^dead, :process, ^judge, _}
    assert %{active: 0, requests: 2, unmeasured: 1} = Session.budget(run.parent).job
    assert Admission.snapshot(ctx.admission).roots[Session.id(run.parent)].spent_requests == 2
  end

  test "a finished judge consumes one request and its reported usage exactly once", ctx do
    run =
      eval_scout(ctx,
        provider_limiter: nil,
        child: [max_requests: 2],
        job_limits: [max_requests: 2]
      )

    assert_receive {:judging, judge}
    send(judge, :finish)
    assert_receive {:lemieux, _, {:subagent, _, {:child_assessed, %{"by" => "model"}}}}
    assert_receive {:lemieux, _, {:subagent, _, {:usage, %{"input_tokens" => 100}}}}
    send(run.worker, :finish)
    assert_receive {:lemieux, _, {:subagent, _, {:usage, %{"input_tokens" => 100}}}}
    refute_receive {:lemieux, _, {:subagent, _, {:usage, _}}}, 20

    assert {:ok, %{status: :ok, usage: %{"cost_usd" => 0.02, "input_tokens" => 200}}} =
             Subagent.await(run.ref, 5000)

    assert %{active: 0, requests: 2, spent_usd: 0.02} = Session.budget(run.parent).job
    assert Admission.snapshot(ctx.admission).roots[Session.id(run.parent)].spent_requests == 2
  end

  test "a completed request releases unused capacity, and resume retains settled spend", ctx do
    {:ok, parent} = Lemieux.start_session(ctx.opts)
    id = Session.id(parent)
    provider = Scripted.new([response("first"), response("second")])

    submit = fn pid, allowance ->
      Subagent.spawn_many(
        pid,
        [req(max_requests: allowance, timeout: 60_000, progress_interval: 60_000)],
        max_cost_usd: 9,
        max_requests: 480,
        providers: %{"scout" => provider}
      )
    end

    {:ok, one} = submit.(parent, 480)
    assert {:ok, %{status: :ok}} = Subagent.await(one, 5000)
    assert Admission.snapshot(ctx.admission).roots[id].spent_requests == 1

    Sync.state(ctx.admission, &(not Map.has_key?(&1.root_accounts, id)), fn ->
      GenServer.stop(parent)
    end)

    {:ok, resumed} = Lemieux.resume_session(Keyword.put(ctx.opts, :resume, id))
    assert {:error, {:root_request_budget_exhausted, %{spent: 1}}} = submit.(resumed, 480)
    {:ok, two} = submit.(resumed, 479)
    assert {:ok, %{status: :ok}} = Subagent.await(two, 5000)
    assert length(Scripted.requests(provider)) == 2

    assert %{spent_requests: 2, spent_micros: 20_000} =
             Admission.snapshot(ctx.admission).roots[id]
  end

  test "a later group cannot omit a tree ceiling", ctx do
    {:ok, parent} = Lemieux.start_session(ctx.opts)
    provider = Scripted.new([response("A"), response("B")])
    opts = [max_cost_usd: 1, providers: %{"scout" => provider}]
    request = req(max_requests: 1, timeout: 60_000, progress_interval: 60_000)
    {:ok, first} = Subagent.spawn_many(parent, [request], Keyword.put(opts, :max_requests, 1))
    assert {:ok, %{status: :ok}} = Subagent.await(first, 5000)

    assert {:error, {:root_request_budget_exhausted, %{ceiling: 1}}} =
             Subagent.spawn_many(parent, [request], opts)

    assert length(Scripted.requests(provider)) == 1
  end

  test "missing usage charges the reservation even when cancellation precedes any text", ctx do
    run = eval_scout(ctx)
    assert :ok = Subagent.cancel(run.ref)

    assert {:ok,
            %{
              status: :cancelled,
              usage: %{
                "cost_usd" => nil,
                "usage_reported" => %{"input" => false, "output" => false}
              }
            }} =
             Subagent.await(run.ref, 5000)

    root = Admission.snapshot(ctx.admission).roots[Session.id(run.parent)]
    assert {root.spent_micros, root.unmeasured_children} == {10_000, 1}
    assert {root.reserved_usd, root.measured_usd, root.unmeasured_usd} == {0.0, 0.0, 0.01}
  end
end
