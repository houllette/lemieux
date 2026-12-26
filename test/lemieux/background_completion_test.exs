defmodule Lemieux.BackgroundCompletionTest do
  use ExUnit.Case, async: true
  alias Lemieux.A2A.Server, as: PeerServer
  alias Lemieux.Background
  alias Lemieux.Background.Completion
  alias Lemieux.CLI.Tasks
  alias Lemieux.Clock.Manual
  alias Lemieux.Environment
  alias Lemieux.Jobs
  alias Lemieux.Jobs.Journal.Files
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Subagent
  alias Lemieux.Subagent.{Definition, Request, Task}
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Tool.Result
  @moduletag :tmp_dir

  defmodule Analysis do
    @behaviour Lemieux.Tool.Configured
    defstruct [:owner]
    @impl true
    def name(_), do: "analyze"
    @impl true
    def description(_), do: "A gated read-only analysis fixture"
    @impl true
    def schema(_), do: %{"type" => "object", "properties" => %{}}
    @impl true
    def read_only?(_), do: true
    @impl true
    def run(tool, _args, context) do
      {:ok, id} =
        Background.start(
          supervisor: context.supervisor,
          session_id: context.session_id,
          root_session_id: context.root_session_id,
          owner: context.session,
          command: "read-only analysis",
          cwd: context.cwd,
          environment: context.environment,
          runner: fn _, _ ->
            send(tool.owner, {:analysis, self(), context.session_id})

            receive do
              :finish -> {:ok, "COUNT=3", 0}
            after
              60_000 -> {:error, :fixture_held_too_long}
            end
          end
        )

      {:ok,
       Result.new("Started; yield until completion.",
         structured_content: %{"task_id" => id, "status" => "running"}
       )}
    end
  end

  setup %{tmp_dir: dir} do
    runtime = :"completion_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    {:ok, parent} =
      Lemieux.start_session(
        supervisor: runtime,
        store: JSONL.new(dir),
        provider: Scripted.new([]),
        model: "test:parent",
        cwd: dir,
        tools: [],
        subscriber: self()
      )

    %{runtime: runtime, parent: parent, dir: dir}
  end

  test "cancellation is idempotent when a peer guard outlives its runtime", %{runtime: runtime} do
    # The guard can find a barrier that shuts down before acknowledging
    # the stop request. Wait for the request to make that ordering certain.
    parent = self()
    registry = Lemieux.Supervisor.background_registry(runtime)

    pid =
      start_supervised!(
        {Elixir.Task,
         fn ->
           {:ok, _} = Registry.register(registry, {:background_completion, "finished"}, nil)
           send(parent, {:registered, self()})

           receive do
             {:system, _, {:terminate, :normal}} -> exit(:shutdown)
           after
             :timer.minutes(1) -> exit(:no_stop_request)
           end
         end}
      )

    ref = Process.monitor(pid)
    assert_receive {:registered, ^pid}
    assert :ok = Completion.cancel(runtime, "finished")
    assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}

    :ok = stop_supervised(Lemieux.Supervisor)
    assert :ok = Completion.cancel(runtime, "finished")
  end

  defp spawn_child(ctx, limit \\ 5, turns \\ 10) do
    provider =
      Map.get_lazy(ctx, :provider, fn ->
        Scripted.new([
          Scripted.tool_call("analysis", "analyze", %{}),
          Scripted.complete("Waiting for analysis."),
          Scripted.complete(JSON.encode!(%{"answer" => "COUNT=3"}))
        ])
      end)

    definition =
      Definition.new(
        id: "analyst",
        description: "Analyze",
        system_prompt: "Analyze",
        model: "test:child",
        tools: [%Analysis{owner: self()}],
        max_requests: limit,
        max_turns: turns
      )

    request = Request.new(definition, Task.new(objective: "Analyze", snapshot: %{"version" => 1}))

    {:ok, group} =
      Subagent.spawn_many(ctx.parent, [request],
        max_cost_usd: 1,
        max_requests: 10,
        providers: %{"analyst" => provider},
        progress: Map.get(ctx, :progress, assess: false)
      )

    {:ok, [child]} = Subagent.children(group)
    assert_receive {:analysis, worker, child_id}
    assert child_id == child.id
    parent_id = Session.id(ctx.parent)

    assert_receive {:lemieux, ^parent_id,
                    {:subagent, [^parent_id, ^child_id], {:finished, :stop}}}

    # This call is serialized after the coordinator handles that first stop.
    assert {:ok, %{status: :running}} = Subagent.inspect(child)
    {group, child, worker, provider}
  end

  test "delegates wait without polling and expose their commands in the parent's native view",
       ctx do
    {group, child, worker, provider} = spawn_child(ctx)
    assert length(Scripted.requests(provider)) == 2

    assert {:ok, %{rows: [%{kind: :agent} = agent, %{kind: :command} = row]}} =
             Tasks.snapshot(ctx.parent)

    assert row.parent_id == agent.id
    assert row.managed? and row.running?
    assert row.owner_id == child.id
    assert row.label =~ "Delegate"
    send(worker, :finish)
    assert {:ok, %{results: [result]}} = Subagent.await(group, 5000)
    assert result.status == :ok
    assert result.answer == "COUNT=3"
    assert length(Scripted.requests(provider)) == 3
    request = List.last(Scripted.requests(provider))
    assert Enum.any?(request.entries, &(&1.type == :user and &1.payload["text"] =~ "COUNT=3"))
    assert :error = Lemieux.session(ctx.runtime, child.id)
    assert {:ok, %{result: ^result}} = Subagent.inspect(child)
    assert length(Scripted.requests(provider)) == 3
  end

  test "the bounded session adapter returns the result after background completion", ctx do
    provider =
      Scripted.new([
        Scripted.tool_call("analysis", "analyze", %{}),
        Scripted.complete("Waiting for analysis."),
        Scripted.complete("COUNT=3")
      ])

    owner = self()

    attempt =
      Elixir.Task.async(fn ->
        Lemieux.Agent.run(
          Lemieux.Agent.Session,
          %{prompt: "Analyze", cwd: ctx.dir, timeout_ms: 60_000},
          supervisor: ctx.runtime,
          sessions_dir: Path.join(ctx.dir, "adapter-sessions"),
          provider: provider,
          model: "test:analyst",
          session_options: [tools: [%Analysis{owner: owner}], max_requests: 5]
        )
      end)

    assert_receive {:analysis, worker, _id}
    send(worker, :finish)
    assert {:ok, observation} = Elixir.Task.await(attempt)
    assert observation["answer"] == "COUNT=3"
    assert observation["tool_metrics"]["requests"] == 3
    assert length(Scripted.requests(provider)) == 3
  end

  test "two commands settle as one completion with both results", ctx do
    provider =
      Scripted.new([
        Scripted.tool_calls([
          %{id: "first", name: "analyze", arguments: %{}},
          %{id: "second", name: "analyze", arguments: %{}}
        ]),
        Scripted.complete("Waiting for both analyses."),
        fn request ->
          receipts =
            Enum.filter(request.entries, &(&1.type == :user and &1.payload["text"] =~ "COUNT=3"))

          assert [receipt] = receipts
          assert length(Regex.scan(~r/COUNT=3/, receipt.payload["text"])) == 2
          Scripted.complete(JSON.encode!(%{"answer" => "Both analyses completed"}))
        end
      ])

    {group, child, first, ^provider} = spawn_child(Map.put(ctx, :provider, provider))
    assert_receive {:analysis, second, child_id}
    assert child_id == child.id
    assert length(Background.list(ctx.runtime, child.id)) == 2
    send(first, :finish)
    send(second, :finish)

    assert {:ok, %{results: [%{answer: "Both analyses completed", status: :ok}]}} =
             Subagent.await(group, 5000)

    assert length(Scripted.requests(provider)) == 3
  end

  defp start_peer(ctx, limit \\ 5) do
    provider =
      Scripted.new([
        Scripted.tool_call("analysis", "analyze", %{}),
        Scripted.complete("Waiting for analysis."),
        Scripted.complete("COUNT=3")
      ])

    server =
      start_supervised!(
        {PeerServer,
         server_name: nil,
         supervisor: ctx.runtime,
         provider: provider,
         model: "test:peer",
         store: JSONL.new(Path.join(ctx.dir, "peer-private")),
         cwd: ctx.dir,
         max_requests: limit,
         tools: [%Analysis{owner: self()}]}
      )

    {server, provider}
  end

  test "A2A peers keep their bounded task open until background results arrive", ctx do
    {server, provider} = start_peer(ctx)
    request = Elixir.Task.async(fn -> PeerServer.ask("Analyze", server: server) end)
    assert_receive {:analysis, worker, _id}
    assert Elixir.Task.yield(request, 20) == nil
    send(worker, :finish)
    assert {:ok, task} = Elixir.Task.await(request)
    assert task.state == :completed
    assert Lemieux.A2A.Task.text(task) =~ "COUNT=3"
    assert length(Scripted.requests(provider)) == 3
  end

  test "A2A cancellation stops background work and revokes its continuation", ctx do
    {server, provider} = start_peer(ctx)
    request = Elixir.Task.async(fn -> PeerServer.ask("Analyze", server: server) end)
    assert_receive {:analysis, worker, id}
    monitor = Process.monitor(worker)
    assert {:ok, %{state: :canceled}} = PeerServer.cancel_task(id, server: server)
    assert {:ok, %{state: :canceled}} = Elixir.Task.await(request)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert length(Scripted.requests(provider)) <= 2
    assert Background.list(ctx.runtime, id) |> Enum.all?(&(&1.status != :running))
  end

  test "A2A completion cannot grow the peer's reserved request allowance", ctx do
    {server, provider} = start_peer(ctx, 2)
    request = Elixir.Task.async(fn -> PeerServer.ask("Analyze", server: server) end)
    assert_receive {:analysis, worker, _id}
    send(worker, :finish)
    assert {:ok, %{state: :failed}} = Elixir.Task.await(request)
    assert length(Scripted.requests(provider)) == 2
  end

  test "durable jobs await background results before recording completion", ctx do
    provider =
      Scripted.new([
        Scripted.tool_call("analysis", "analyze", %{}),
        Scripted.complete("Waiting for analysis."),
        Scripted.complete("COUNT=3")
      ])

    owner = self()
    store = JSONL.new(Path.join(ctx.dir, "job-sessions"))

    factory = fn _job ->
      # Jobs.attach/2 only delivers future events. Hold the first turn until
      # the test can observe it, even if dispatch wins the race with attach.
      send(owner, {:preparing, self()})

      receive do
        :attached ->
          {:ok,
           [provider: provider, model: "test:job", store: store, tools: [%Analysis{owner: owner}]]}
      after
        60_000 -> {:error, :fixture_held_too_long}
      end
    end

    manager =
      start_supervised!(
        {Jobs,
         supervisor: ctx.runtime,
         journal: Files.new(Path.join(ctx.dir, "journal")),
         store: store,
         factory: factory,
         authorize: fn _, _, _ -> :ok end}
      )

    assert {:ok, job} =
             Jobs.submit(manager, %{
               "prompt" => "Analyze",
               "cwd" => ctx.dir,
               "limits" => %{"max_requests" => 5}
             })

    id = job["id"]
    session_id = job["session_id"]
    assert_receive {:preparing, factory_pid}
    assert {:ok, _} = Jobs.attach(manager, id)
    send(factory_pid, :attached)

    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "running"}}}
    assert_receive {:lemieux_job, ^id, {:session, ^session_id, {:tool_call, %{name: "analyze"}}}}
    assert_receive {:analysis, worker, ^session_id}
    assert_receive {:lemieux_job, ^id, {:session, ^session_id, {:finished, :stop}}}
    assert {:ok, %{"status" => "running"}} = Jobs.get(manager, id)
    send(worker, :finish)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "completed"} = completed}}
    assert inspect(completed["result"]) =~ "COUNT=3"
    assert length(Scripted.requests(provider)) == 3
  end

  test "native cancellation revokes the child's continuation and settles the delegate", ctx do
    {group, _child, _worker, provider} = spawn_child(ctx)
    {:ok, %{rows: [%{kind: :agent}, %{kind: :command} = row]}} = Tasks.snapshot(ctx.parent)
    assert :ok = Tasks.action(ctx.parent, row.id, :cancel)
    assert {:ok, %{results: [result]}} = Subagent.await(group, 5000)
    assert result.status == :cancelled
    assert length(Scripted.requests(provider)) == 2
    assert {:ok, %{rows: rows}} = Tasks.snapshot(ctx.parent)
    assert Enum.all?(rows, &(&1.status == "cancelled"))
  end

  test "completion cannot extend a child's request allowance", ctx do
    {group, _child, worker, provider} = spawn_child(ctx, 2)
    send(worker, :finish)
    assert {:ok, %{results: [result]}} = Subagent.await(group, 5000)
    assert result.status == :budget_exhausted
    assert length(Scripted.requests(provider)) == 2
  end

  test "group cancellation stops the waiting process and cannot resume it later", ctx do
    {group, child, worker, provider} = spawn_child(ctx)
    ref = Process.monitor(worker)
    assert :ok = Subagent.cancel(group, :test_cancel)
    assert {:ok, %{results: [%{status: :cancelled}]}} = Subagent.await(group, 5000)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}
    assert Background.list(ctx.runtime, child.id) |> Enum.all?(&(&1.status != :running))
    assert length(Scripted.requests(provider)) == 2
  end

  test "completion preserves the bounded assignment's turn limit", ctx do
    {group, _child, worker, provider} = spawn_child(ctx, 5, 2)
    send(worker, :finish)
    assert {:ok, %{results: [%{status: :failed}]}} = Subagent.await(group, 5000)
    assert length(Scripted.requests(provider)) == 2
  end

  test "a running background command does not spend a progress-judge request", ctx do
    {group, child, worker, provider} = spawn_child(Map.put(ctx, :progress, assess: :model))
    {:ok, coordinator} = Subagent.group(group)
    send(coordinator, {:child_clock, child.id})
    parent_id = Session.id(ctx.parent)
    child_id = child.id
    assert_receive {:lemieux, ^parent_id, {:subagent, [^parent_id], {:child_assessed, payload}}}
    assert payload["child_id"] == child_id
    assert payload["by"] == "activity"
    assert payload["note"] =~ "background command"
    assert length(Scripted.requests(provider)) == 2
    send(worker, :finish)
    assert {:ok, %{results: [%{status: :ok}]}} = Subagent.await(group, 5000)
  end

  test "delivers terminal snapshot even when the background task expires before poll", ctx do
    clock = Manual.new()
    owner = self()

    provider =
      Scripted.new([
        fn request ->
          assert Enum.any?(
                   request.entries,
                   &(&1.type == :user and &1.payload["text"] =~ "EXPIRED_RESULT")
                 )

          Scripted.complete("done with expired result")
        end
      ])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: ctx.runtime,
        store: JSONL.new(Path.join(ctx.dir, "expired-completion")),
        provider: provider,
        model: "test:expired",
        cwd: ctx.dir,
        tools: [],
        subscriber: self()
      )

    session_id = Session.id(session)

    {:ok, task_id} =
      Background.start(
        supervisor: ctx.runtime,
        session_id: session_id,
        owner: session,
        command: "fast expiring task",
        cwd: ctx.dir,
        environment: Environment.local(),
        retention_ms: 10,
        clock: clock,
        runner: fn _, _ ->
          send(owner, {:expired_worker, self()})

          receive do
            :finish -> {:ok, "EXPIRED_RESULT", 0}
          after
            60_000 -> {:error, :fixture_held_too_long}
          end
        end
      )

    assert_receive {:expired_worker, worker}
    assert :waiting = Completion.settle(session)

    registry = Sup.background_registry(ctx.runtime)
    [{completion, _}] = Registry.lookup(registry, {:background_completion, session_id})
    [{task_pid, _}] = Registry.lookup(registry, {session_id, task_id})
    task_ref = Process.monitor(task_pid)

    # Freeze Completion so the task finishes AND expires before Completion
    # processes the terminal {:lemieux_background, %{task: snapshot}} message.
    :ok = :sys.suspend(completion)
    send(worker, :finish)
    assert {:ok, %{status: :exited}} = Background.await(ctx.runtime, session_id, task_id)

    Manual.advance(clock, 10, settle: task_pid)
    assert_receive {:DOWN, ^task_ref, :process, ^task_pid, :normal}
    LemieuxTest.Sync.unregistered(registry, {session_id, task_id})
    assert Background.poll(ctx.runtime, session_id, task_id) == {:error, :not_found}

    :ok = :sys.resume(completion)

    assert_receive {:lemieux, ^session_id, {:finished, :stop}}
    assert length(Scripted.requests(provider)) == 1
  end
end
