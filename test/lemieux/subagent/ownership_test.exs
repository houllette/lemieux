defmodule Lemieux.Subagent.OwnershipTest do
  use ExUnit.Case, async: true

  alias Lemieux.Clock.Manual
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Subagent
  alias Lemieux.Subagent.Admission
  alias Lemieux.Subagent.Definition
  alias Lemieux.Subagent.Replay
  alias Lemieux.Subagent.Request
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Writers
  alias LemieuxTest.Sync

  # Hold the acknowledgement after a durable write. This lets a test
  # terminate the coordinator at a precise point without a sleep.
  defmodule Barrier do
    @behaviour Lemieux.Store
    @impl true
    def read({store, _, _}, id), do: Store.read(store, id)

    @impl true
    def list_sessions({store, _, _}), do: Store.list_sessions(store)

    @impl true
    def append({store, owner, type}, id, entries) do
      :ok = Store.append(store, id, entries)

      if Enum.any?(entries, &(&1.type == type and &1.payload["group_id"])) do
        send(owner, {:recorded, self(), type})

        receive do
          :ack -> :ok
        after
          60_000 -> raise "unreleased store barrier"
        end
      end

      :ok
    end
  end

  @moduletag :tmp_dir

  setup ctx do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Sup, name: runtime, subagents: [max_active_runtime: 2]})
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

    {:ok, parent} = Lemieux.start_session(opts)

    %{
      runtime: runtime,
      parent: parent,
      id: Session.id(parent),
      store: store,
      opts: opts,
      admission: Sup.subagent_admission(runtime)
    }
  end

  defp req(id) do
    definition =
      Definition.new(
        id: id,
        model: "test:child",
        tools: [Lemieux.Tools.Read],
        description: "Scout",
        system_prompt: "Investigate",
        max_requests: 3
      )

    task = Subagent.Task.new(objective: "Study #{id}", snapshot: %{"revision" => "fixture"})
    Request.new(definition, task)
  end

  defp finished do
    Scripted.new([Scripted.complete(~s({"answer":"done"}), usage: %{"cost_usd" => 0.01})])
  end

  defp gated(id, first \\ []) do
    owner = self()

    Scripted.new(
      first ++
        [
          fn _ ->
            send(owner, {:waiting, id, self()})

            receive do
              :resume -> Scripted.complete(~s({"answer":"done"}), usage: %{"cost_usd" => 0.01})
            after
              60_000 -> raise "gate not released"
            end
          end
        ]
    )
  end

  defp start(ctx, pairs, opts \\ []) do
    providers = Map.new(pairs)
    opts = Keyword.merge([max_cost_usd: 1, providers: providers], opts)
    {:ok, ref} = Subagent.spawn_many(ctx.parent, Enum.map(pairs, fn {id, _} -> req(id) end), opts)
    {:ok, refs} = Subagent.children(ref)
    {:ok, pid} = Subagent.group(ref)
    {ref, refs, pid}
  end

  defp facts(ctx) do
    {:ok, entries} = Store.read(ctx.store, ctx.id)
    Enum.frequencies_by(entries, & &1.type)
  end

  for phase <- [:subagent_result, :subagent_group_result] do
    @phase phase
    test "loss after the #{@phase} write preserves the receipt and one notification", ctx do
      store = {Barrier, {ctx.store, self(), @phase}}
      {:ok, parent} = Lemieux.start_session(Keyword.put(ctx.opts, :store, store))
      parent_id = Session.id(parent)
      here = %{ctx | parent: parent, id: parent_id}
      {ref, [_child], group} = start(here, [{"hold", gated("hold")}])
      assert_receive {:waiting, "hold", worker}
      monitor = Process.monitor(group)
      send(worker, :resume)
      assert_receive {:recorded, ^parent, @phase}
      Process.exit(group, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^group, :killed}
      send(parent, :ack)
      assert {:ok, %{status: :ok, results: [%{answer: "done"}]}} = Subagent.await(ref)
      assert_receive {:lemieux, ^parent_id, {:subagent, _, {:child_finished, _}}}
      assert_receive {:lemieux, ^parent_id, {:subagent, _, {:group_finished, _}}}
      refute_receive {:lemieux, ^parent_id, {:subagent, _, {:group_finished, _}}}, 20
      refute_receive {:lemieux, ^parent_id, {:subagent, _, {:child_finished, _}}}, 20
      assert facts(here)[:subagent_result] == 1
      assert facts(here)[:subagent_group_result] == 1

      assert %{spent_requests: 1, unmeasured_children: 0} =
               Admission.snapshot(ctx.admission).roots[parent_id]

      assert Session.info(parent).status == :idle
    end
  end

  test "a dead session fails just its child and releases its worker", ctx do
    {ref, [sibling, held], group} = start(ctx, [{"fast", finished()}, {"hold", gated("hold")}])
    assert_receive {:waiting, "hold", worker}
    assert {:ok, %{status: :ok}} = Subagent.await(sibling, 5000)
    {:ok, child} = Lemieux.session(ctx.runtime, held.id)
    dead = Process.monitor(worker)
    retired = Process.monitor(group)
    Process.exit(child, :kill)
    assert_receive {:DOWN, ^dead, :process, ^worker, _}

    assert {:ok, %{status: :partial, results: [success, failure]} = result} =
             Subagent.await(ref, 5000)

    assert {success.status, success.answer, failure.status} == {:ok, "done", :failed}
    assert Enum.any?(failure.uncertainties, &String.contains?(&1, "session_crashed"))
    assert_receive {:DOWN, ^retired, :process, ^group, :normal}
    assert facts(ctx)[:subagent_result] == 2
    assert facts(ctx)[:subagent_group_result] == 1
    assert {:ok, ^result} = Replay.group_result(ctx.store, ctx.id, ref.id)
    assert Session.info(ctx.parent).status == :idle
  end

  test "orderly coordinator shutdown records why the running child stopped", ctx do
    {ref, [gone, child], group} = start(ctx, [{"gone", gated("gone")}, {"hold", gated("hold")}])
    assert_receive {:waiting, "gone", first_worker}
    first_down = Process.monitor(first_worker)
    assert_receive {:waiting, "hold", worker}
    worker_down = Process.monitor(worker)
    {:ok, session} = Lemieux.session(ctx.runtime, gone.id)
    down = Process.monitor(session)

    # Hold the child's DOWN in the group's mailbox. Shutdown must tolerate a
    # session that just disappeared and still cancel the live child itself.
    :ok = :sys.suspend(group)

    try do
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^down, :process, ^session, :killed}
    after
      :ok = GenServer.stop(group, :shutdown)
    end

    assert_receive {:DOWN, ^first_down, :process, ^first_worker, _}
    assert_receive {:DOWN, ^worker_down, :process, ^worker, _}
    assert {:ok, %{results: [%{status: :failed}, %{status: :failed}]}} = Subagent.await(ref)
    assert {:ok, entries} = Store.read(ctx.store, child.id)

    assert [%{"reason" => "group_terminated"}] =
             for(entry <- entries, entry.type == :cancelled, do: entry.payload)

    assert Admission.snapshot(ctx.admission).active == 0
  end

  test "loss of the coordinator stops outstanding work and reconciles the parent once", ctx do
    {ref, [first, held], group} = start(ctx, [{"fast", finished()}, {"hold", gated("hold")}])
    assert_receive {:waiting, "hold", worker}
    assert {:ok, %{answer: "done"}} = Subagent.await(first, 5000)
    {:ok, child} = Lemieux.session(ctx.runtime, held.id)
    child_down = Process.monitor(child)
    worker_down = Process.monitor(worker)
    waiter = Task.async(fn -> Subagent.await(ref) end)
    Sync.state(group, &(&1.waiters != []))
    Process.exit(group, :kill)
    assert_receive {:DOWN, ^child_down, :process, ^child, _}
    assert_receive {:DOWN, ^worker_down, :process, ^worker, _}
    assert {:ok, %{status: :partial, results: [ok, lost]} = result} = Task.await(waiter)
    assert ok.answer == "done" and lost.status == :failed
    assert lost.usage["cost_usd"] == nil
    assert {:ok, ^result} = Subagent.await(ref)
    assert {:ok, ^lost} = Subagent.await(held)
    assert Session.info(ctx.parent).status == :idle
    assert {:ok, []} = Subagent.current(ctx.parent)
    assert facts(ctx)[:subagent_group_result] == 1
    assert facts(ctx)[:subagent_result] == 2
    assert Admission.snapshot(ctx.admission).active == 0
  end

  test "cancelling a group whose only child is queued writes one group result", ctx do
    {active, _, _} = start(ctx, [{"one", gated("one")}, {"two", gated("two")}])
    assert_receive {:waiting, "one", _}
    assert_receive {:waiting, "two", _}
    {:ok, other_parent} = Lemieux.start_session(ctx.opts)
    other = %{ctx | parent: other_parent, id: Session.id(other_parent)}
    {queued, [_], _} = start(other, [{"three", gated("three")}])
    assert Admission.snapshot(ctx.admission).queued == 1
    assert :ok = Subagent.cancel(queued)
    assert {:ok, %{status: :cancelled}} = Subagent.await(queued)
    assert facts(other)[:subagent_result] == 1
    assert facts(other)[:subagent_group_result] == 1
    assert :ok = Subagent.cancel(active)
  end

  test "a queued admission processed after the group deadline starts no session", ctx do
    {active, _, _} = start(ctx, [{"one", gated("one")}, {"two", gated("two")}])
    assert_receive {:waiting, "one", _}
    assert_receive {:waiting, "two", _}
    {:ok, parent} = Lemieux.start_session(ctx.opts)
    id = Session.id(parent)
    clock = Manual.new()
    provider = finished()

    {queued, [child], group} =
      start(%{ctx | parent: parent, id: id}, [{"three", provider}], timeout: 100, clock: clock)

    assert Admission.snapshot(ctx.admission).queued == 1

    :ok = :sys.suspend(group)

    try do
      assert :ok = Subagent.cancel(active)
      assert Admission.snapshot(ctx.admission).queued == 0
      Manual.advance(clock, 101)
    after
      :ok = :sys.resume(group)
    end

    assert {:ok, %{status: :timeout}} = Subagent.await(queued)
    assert_receive {:lemieux, ^id, {:subagent, _, {:group_finished, _}}}
    refute_received {:lemieux, ^id, {:subagent, _, {:child_started, _}}}
    assert {:error, :not_found} = Store.read(ctx.store, child.id)
    assert Scripted.requests(provider) == []
  end

  test "malformed request ceilings fail before ownership or admission", ctx do
    for cap <- [-1, 0, "1", 1.5] do
      assert {:error, {:invalid_tree_request_budget, ^cap}} =
               Subagent.spawn_many(ctx.parent, [req("one")], max_cost_usd: 1, max_requests: cap)
    end

    assert {:ok, []} = Subagent.current(ctx.parent)
    assert is_nil(facts(ctx)[:subagent_spawn])
  end

  test "retiring sessions releases resources while refs retain policy-checked results", ctx do
    for i <- 1..5 do
      id = "scout-#{i}"
      {ref, [child], group} = start(ctx, [{id, gated(id)}])
      assert_receive {:waiting, ^id, worker}
      send(worker, :resume)
      monitor = Process.monitor(group)
      assert {:ok, %{status: :ok}} = Subagent.await(ref, 5000)
      assert_receive {:DOWN, ^monitor, :process, ^group, _}
      assert :error = Lemieux.session(ctx.runtime, child.id)
      assert {:ok, [^child]} = Subagent.children(ref)
      assert {:ok, %{status: :ok, session: %{entries: [_ | _]}}} = Subagent.inspect(child)
      assert {:ok, %{session: summary}} = Subagent.inspect(child, include_entries: false)
      refute Map.has_key?(summary, :entries)
      assert :ok = Subagent.cancel(ref)
    end

    assert DynamicSupervisor.count_children(Sup.session_supervisor(ctx.runtime)).active == 1

    assert DynamicSupervisor.count_children(Sup.subagent_group_supervisor(ctx.runtime)).active ==
             0
  end

  test "a recorded read still in the middle of a run looks incomplete to replay", ctx do
    p = gated("hold", [Scripted.tool_call("r", "read", %{"path" => "missing.ex"})])
    {ref, [child], _} = start(ctx, [{"hold", p}])
    assert_receive {:waiting, "hold", worker}
    assert {:ok, entries} = Store.read(ctx.store, child.id)
    assert List.last(entries).type == :request

    assert {:ok, %{groups: [%{children: [%{status: :incomplete}]}]}} =
             Replay.tree(ctx.store, ctx.id)

    send(worker, :resume)
    assert {:ok, %{status: :ok}} = Subagent.await(ref, 5000)
  end

  test "a child cannot become a parent and observer timeout does not cancel the group", ctx do
    {root, [child], group} = start(ctx, [{"hold", gated("hold")}])
    assert_receive {:waiting, "hold", worker}
    {:ok, child_pid} = Lemieux.session(ctx.runtime, child.id)

    assert {:error, :delegated_parent} =
             Subagent.spawn_many(child_pid, [req("nested")],
               max_cost_usd: 1,
               providers: %{"nested" => finished()}
             )

    assert {:error, :timeout} = Subagent.await(root, 0)
    assert {:error, :timeout} = Subagent.await(child, 0)
    assert :sys.get_state(group).waiters == []
    watcher = spawn(fn -> Subagent.await(child) end)
    Sync.state(group, &(&1.waiters != []))
    Process.exit(watcher, :kill)
    Sync.state(group, &(&1.waiters == []))
    send(worker, :resume)
    assert {:ok, %{status: :ok}} = Subagent.await(root, 5000)
  end

  test "inspection and await preserve the host policy and capability after retirement", ctx do
    policy = fn
      :inspect, _ -> {:error, :disabled}
      :await, %{child_id: id} when is_binary(id) -> {:error, :private}
      _, _ -> :ok
    end

    {ref, [child], pid} = start(ctx, [{"hold", gated("hold")}], authorize: policy)
    assert_receive {:waiting, "hold", worker}
    assert {:error, {:denied, :disabled}} = Subagent.inspect(child)
    assert {:error, :unauthorized} = Subagent.await(%{child | id: nil}, 5000)
    dead = Process.monitor(pid)
    send(worker, :resume)
    assert {:ok, %{status: :ok}} = Subagent.await(ref, 5000)
    assert_receive {:DOWN, ^dead, :process, ^pid, :normal}
    assert {:error, {:denied, :disabled}} = Subagent.inspect(child)
    assert {:error, {:denied, :private}} = Subagent.await(child)
    assert {:error, :unauthorized} = Subagent.await(%{child | id: nil})
    assert {:error, :unauthorized} = Subagent.inspect(%{child | control_token: make_ref()})
    assert {:error, :unauthorized} = Subagent.await(%{ref | control_token: make_ref()})
    assert {:error, :unauthorized} = Subagent.inspect(%{child | id: "another-child"})
    assert {:ok, resumed} = restart(ctx)
    assert {:error, :unauthorized} = Subagent.await(ref)
    assert {:ok, []} = Subagent.current(resumed)
  end

  test "parent resume settles missing results once without replaying work", ctx do
    provider = gated("hold")

    {ref, [done, held], group} =
      start(ctx, [{"fast", finished()}, {"hold", provider}], max_requests: 6)

    assert_receive {:waiting, "hold", worker}
    assert {:ok, %{status: :ok} = answer} = Subagent.await(done)
    group_down = Process.monitor(group)
    worker_down = Process.monitor(worker)
    parent_down = Process.monitor(ctx.parent)
    Process.exit(ctx.parent, :kill)
    assert_receive {:DOWN, ^parent_down, :process, _, _}
    assert_receive {:DOWN, ^group_down, :process, _, _}
    assert_receive {:DOWN, ^worker_down, :process, _, _}

    assert {:ok, %{groups: [%{status: :incomplete}]}} = Replay.tree(ctx.store, ctx.id)

    resume = Keyword.put(ctx.opts, :resume, ctx.id)

    for _ <- 1..2 do
      assert {:ok, resumed} = Lemieux.resume_session(resume)
      assert {:ok, []} = Subagent.current(resumed)

      assert {:ok, %{status: :partial, results: [^answer, interrupted]}} =
               Replay.group_result(ctx.store, ctx.id, ref.id)

      assert {interrupted.status, interrupted.transcript_id} == {:failed, held.id}
      assert interrupted.stop_reason == "parent_lost"
      assert interrupted.evidence["status"] == "incomplete"
      assert {:error, :unauthorized} = Subagent.await(ref)
      assert facts(ctx)[:subagent_result] == 2
      assert facts(ctx)[:subagent_group_result] == 1
      assert Session.subagent_budget(resumed).spent_requests == 4
      GenServer.stop(resumed)
    end

    assert length(Scripted.requests(provider)) == 1
  end

  test "a resumed child keeps its depth even if the worker died before writing its envelope",
       ctx do
    for outcome <- [:finished, :interrupted] do
      {ref, [held], _group} = start(ctx, [{"hold", gated("hold")}])
      assert_receive {:waiting, "hold", worker}
      {:ok, session} = Lemieux.session(ctx.runtime, held.id)

      case outcome do
        :finished -> send(worker, :resume)
        :interrupted -> Process.exit(session, :kill)
      end

      assert {:ok, _} = Subagent.await(ref)
      assert {:ok, entries} = Store.read(ctx.store, held.id)
      assert Lemieux.Transcript.delegated?(entries, held.id)
      refute Lemieux.Transcript.delegated?(entries, "independent-fork")

      assert {:ok, resumed} =
               Lemieux.resume_session(
                 Keyword.merge(ctx.opts, resume: held.id, job_limits: [max_requests: 5])
               )

      assert {:error, :delegated_parent} =
               Subagent.spawn_many(resumed, [req("nested")],
                 max_cost_usd: 1,
                 providers: %{"nested" => finished()}
               )

      # A fresh budget and a new PID do not turn a child into a top-level
      # writer coordinator. Reject this before asking the host to authorize.
      plan = Writers.Plan.new(id: "one", task: "Implement", paths: ["a.ex"], tools: ["write"])

      assert {:error, :delegated_parent} =
               Writers.start(resumed, [plan],
                 workspace: {Writers.Worktree, %{}},
                 authorize: fn _, _, _ -> {:error, :reached_writer_authorization} end,
                 factory: fn _, _ -> flunk("writer started") end,
                 verify: fn _, _, _ -> flunk("writer verified") end,
                 checks: fn _ -> flunk("writer integrated") end
               )

      GenServer.stop(resumed)
    end
  end

  defp restart(ctx) do
    GenServer.stop(ctx.parent)
    Lemieux.resume_session(Keyword.put(ctx.opts, :resume, ctx.id))
  end
end
