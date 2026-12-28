defmodule Lemieux.JobsTest do
  use ExUnit.Case, async: true
  alias Lemieux.Entry
  alias Lemieux.Jobs
  alias Lemieux.Jobs.Journal
  alias Lemieux.Jobs.Journal.Files
  alias Lemieux.Jobs.Recovery
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store
  alias Lemieux.Subagent.Definition
  @moduletag :tmp_dir

  defmodule HeldTool do
    alias Lemieux.Tool.Result
    @behaviour Lemieux.Tool.Configured
    defstruct [:owner, :path, class: "external", hold?: true]
    @impl true
    def name(_tool), do: "held"
    @impl true
    def description(_tool), do: "A controlled effect fixture"
    @impl true
    def schema(_tool), do: %{"type" => "object", "properties" => %{}}
    @impl true
    def metadata(tool),
      do: %{
        effects: %{
          class: tool.class,
          external_cost: %{maximum_usd: if(tool.class == "read", do: 0, else: 0.2)}
        }
      }

    @impl true
    def run(tool, args, _context) do
      if tool.class != "read", do: File.write!(tool.path, "effect\n", [:append])
      send(tool.owner, {:entered, self(), args})

      if tool.hold? do
        receive do
          :finish -> :ok
        end
      end

      {:ok,
       Result.new("effect finished",
         cost: %{"usd" => if(tool.class == "read", do: 0, else: 0.2)}
       )}
    end
  end

  defmodule PausedStore do
    @behaviour Lemieux.Store
    @impl true
    def append(state, id, entries) do
      if Enum.any?(entries, &(&1.type == Map.get(state, :pause_type, :tool_result))) do
        send(state.owner, {:before_append, self()})

        receive do
          :persist -> :ok
        end
      end

      Lemieux.Store.append(state.store, id, entries)
    end

    @impl true
    def read(state, id) do
      result = Lemieux.Store.read(state.store, id)

      # Only the manager's read after session startup decides whether to
      # submit the intent. The startup reads can also find no transcript.
      with {:error, :not_found} <- result,
           %{runtime: runtime} <- state,
           {:ok, writer} when writer != self() <- Lemieux.session(runtime, id) do
        send(state.owner, {:missing_transcript, self(), id, writer})
      end

      result
    end

    @impl true
    def list_sessions(state), do: Lemieux.Store.list_sessions(state.store)
    @impl true
    def lock(state, id), do: Lemieux.Store.lock(state.store, id)
    @impl true
    def unlock(state, id, lock), do: Lemieux.Store.unlock(state.store, id, lock)
  end

  setup %{tmp_dir: dir} do
    %{runtime: runtime, store: store} =
      LemieuxTest.SessionFixtures.runtime(Path.join(dir, "sessions"))

    journal = Files.new(Path.join(dir, "jobs"))
    %{runtime: runtime, journal: journal, store: store, dir: dir}
  end

  defp host(context, provider, extra \\ []) do
    {session_options, extra} = Keyword.pop(extra, :session_options, [])

    factory = fn _job ->
      {:ok,
       Keyword.merge(
         [
           provider: provider,
           model: "test:model",
           tools: [],
           provider_retry: false,
           compact_at: nil
         ],
         session_options
       )}
    end

    authorize = fn _action, _job, authority ->
      if authority == :owner, do: :ok, else: {:error, :unauthorized}
    end

    Jobs.start_link(
      [
        supervisor: context.runtime,
        journal: context.journal,
        store: context.store,
        factory: factory,
        authorize: authorize
      ]
      |> Keyword.merge(extra)
    )
  end

  # Subscribers see only future events. Hold the first provider response
  # until the observer is registered, even when dispatch beats attachment.
  defp submit_observed(context, response, options \\ []) do
    owner = self()

    provider =
      Scripted.new([
        fn _ ->
          send(owner, {:awaiting_observer, self()})

          receive do
            :attached -> response
          after
            60_000 -> raise "observer was not attached"
          end
        end
      ])

    {:ok, manager} = host(context, provider, session_options: options)
    {:ok, %{"id" => id} = job} = Jobs.submit(manager, intent(context), :owner)
    assert_receive {:awaiting_observer, worker}
    {:ok, _} = Jobs.attach(manager, id, self(), :owner)
    send(worker, :attached)
    {manager, job, provider}
  end

  defp attach_and_recover(manager, id) do
    {:ok, _} = Jobs.attach(manager, id, self(), :owner)
    assert :ok = Jobs.recover(manager, id, :owner)
  end

  defp interrupt(context, manager, job) do
    {:ok, session} = Lemieux.session(context.runtime, job["session_id"])
    root = Process.monitor(session)
    monitor = Process.monitor(manager)
    Process.unlink(manager)
    LemieuxTest.Sync.kill_and_wait(manager, monitor)
    assert_receive {:DOWN, ^root, :process, ^session, _reason}
  end

  # The journal may return a short page. Keep the real filesystem, ordering
  # and locks, but cross several page boundaries with a handful of jobs.
  defmodule ShortPages do
    @behaviour Journal

    @impl true
    def scan(journal, "job-", cursor, 100), do: Journal.scan(journal, "job-", cursor, 2)

    @impl true
    defdelegate read(journal, key), to: Journal
    @impl true
    defdelegate write(journal, key, revision, value), to: Journal
    @impl true
    defdelegate lock(journal, key), to: Journal
    @impl true
    defdelegate unlock(journal, key, token), to: Journal
  end

  defp short_pages(context, ids) do
    for id <- ids, do: historical_job(context, id)
    %{context | journal: {ShortPages, context.journal}}
  end

  defp interrupted_job(context, fields) do
    id = Lemieux.ID.generate()
    session = Lemieux.ID.generate()

    job = %{
      "version" => 1,
      "status" => "interrupted",
      "id" => id,
      "attempt" => 1,
      "session_id" => session,
      "sessions" => [session],
      "intent" => intent(context, [{"timeout_ms", 60_000}])
    }

    {:ok, _} = Journal.write(context.journal, "job-" <> id, 0, Map.merge(job, fields))
    id
  end

  defp historical_job(context, id) do
    job = %{"version" => 1, "status" => "completed", "id" => id, "sessions" => ["s" <> id]}
    {:ok, _} = Journal.write(context.journal, "job-" <> id, 0, job)
  end

  test "denied first and middle pages do not hide later readable jobs", context do
    context = short_pages(context, ~w(1 2 3 4 5 6 7 8))

    policy = fn
      :list, _, _ -> :ok
      :read, %{"id" => id}, allowed -> if id in allowed, do: :ok, else: {:error, :unauthorized}
    end

    {:ok, manager} = host(context, Scripted.new([]), authorize: policy)
    assert {:ok, [%{"id" => "3"}]} = Jobs.list(manager, nil, ["3", "8"])
    assert {:ok, [%{"id" => "8"}]} = Jobs.list(manager, "3", ["3", "8"])
    assert {:ok, [%{"id" => "7"}]} = Jobs.list(manager, "3", ["7"])
    assert {:ok, []} = Jobs.list(manager, "8", ["8"])
    assert {:ok, []} = Jobs.list(manager, nil, [])
    GenServer.stop(manager)
  end

  test "a denied page yields to another request and rechecks authorization before continuing",
       context do
    context = short_pages(context, ~w(1 2 3))
    owner = self()
    revoked = :atomics.new(1, [])

    policy = fn
      :list, _, :reader ->
        if :atomics.get(revoked, 1) == 0, do: :ok, else: {:error, :revoked}

      :read, _, :admin ->
        :atomics.put(revoked, 1, 1)

      :read, %{"id" => "2"}, :reader ->
        send(owner, :end_of_page)

        receive do
          :resume -> {:error, :denied}
        end

      :read, %{"id" => "3"}, :reader ->
        :ok

      :read, _, :reader ->
        {:error, :denied}
    end

    {:ok, manager} = host(context, Scripted.new([]), authorize: policy)
    listing = Task.async(fn -> Jobs.list(manager, nil, :reader) end)
    assert_receive :end_of_page
    request = :gen_server.send_request(manager, {:get, "3", :admin})
    send(manager, :resume)
    assert {:reply, {:ok, %{"id" => "3"}}} = :gen_server.receive_response(request, :infinity)
    assert {:error, :revoked} = Task.await(listing)
    GenServer.stop(manager)
  end

  test "unreadable approval and budget history cannot take down unrelated work", context do
    historical_job(context, "old")
    historical_job(context, "other")

    :ok =
      Store.append(context.store, "sold", [%{Entry.new(:user, %{"text" => "fixture"}) | v: 999}])

    File.write!(Path.join(context.dir, "jobs/budget-other.json"), "{}")
    provider = held(:dispatched)

    {:ok, manager} = host(context, provider)
    {:ok, job} = Jobs.submit(manager, intent(context), :owner)
    assert_receive :dispatched

    assert {:error, {:pending_unavailable, "sold", {:unreadable, _, _}}} =
             Jobs.get(manager, "old", :owner)

    assert {:error, {:budget_unavailable, :unreadable_record}} =
             Jobs.attach(manager, "other", self(), :owner)

    assert {:ok, %{"status" => "running"}} = Jobs.get(manager, job["id"], :owner)
    assert :ok = Jobs.cancel(manager, job["id"], :owner)
    assert {:ok, %{"status" => "cancelled"}} = Jobs.get(manager, job["id"], :owner)
    GenServer.stop(manager)
  end

  test "a submission can tighten one worker limit while inheriting the other", context do
    provider = Scripted.new([Scripted.complete("must not run")], estimated_cost_usd: 0.1)

    {:ok, manager} =
      host(context, provider, session_options: [job_limits: [max_requests: 1, max_cost_usd: 5]])

    submission = intent(context, [{"limits", %{"max_cost_usd" => 0}}])
    {:ok, %{"id" => id}} = Jobs.submit(manager, submission, :owner)
    {:ok, snapshot} = Jobs.attach(manager, id, self(), :owner)

    if snapshot["status"] != "limited" do
      assert_receive {:lemieux_job, ^id, {:status, %{"status" => "limited"}}}
    end

    {:ok, limited} = Jobs.get(manager, id, :owner)

    assert limited["limits"] == %{
             "submitted" => %{"max_cost_usd" => 0},
             "worker" => %{"max_requests" => 1, "max_cost_usd" => 5},
             "previous" => %{},
             "effective" => %{"max_requests" => 1, "max_cost_usd" => 0}
           }

    assert Scripted.requests(provider) == []
    GenServer.stop(manager)
  end

  test "recovery cannot raise an earlier worker cap or refund a consumed request", context do
    limits = %{"max_requests" => 1, "max_cost_usd" => 1}
    id = interrupted_job(context, %{"limits" => %{"effective" => limits}})

    {:ok, _} =
      Journal.write(context.journal, "budget-" <> id, 0, %{"requests" => 1, "spent_usd" => 0.1})

    provider = Scripted.new([Scripted.complete("must not run")], estimated_cost_usd: 0.1)

    {:ok, manager} =
      host(context, provider, session_options: [job_limits: [max_requests: 5, max_cost_usd: 0.8]])

    attach_and_recover(manager, id)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "limited"}}}
    {:ok, limited} = Jobs.get(manager, id, :owner)
    assert limited["budget"]["requests"] == 1
    assert limited["budget"]["spent_usd"] == 0.1
    assert limited["limits"]["effective"] == %{"max_requests" => 1, "max_cost_usd" => 0.8}
    assert limited["limits"]["previous"] == limits
    assert Scripted.requests(provider) == []
    GenServer.stop(manager)
  end

  test "pending approvals survive host loss and require the new attempt's authority", context do
    args = %{"path" => "approved.txt", "content" => "once"}

    options = [
      tools: [Lemieux.Tools.Write],
      hooks: [before_tool_call: fn _, _ -> :pending end],
      approval_timeout: :infinity
    ]

    {manager, %{"id" => id, "session_id" => session_id} = job, original} =
      submit_observed(context, Scripted.tool_call("write-1", "write", args), options)

    assert_receive {:lemieux_job, ^id,
                    {:session, ^session_id, {:tool_approval, %{id: "write-1"}}}}

    {:ok, waiting} = Jobs.get(manager, id, :owner)
    interrupt(context, manager, job)

    fresh = Scripted.new([Scripted.complete("done")])
    {:ok, rebuilt} = host(context, fresh, session_options: options)
    {:ok, restored} = Jobs.get(rebuilt, id, :owner)
    assert restored["status"] == "interrupted"
    assert [%{"call_id" => "write-1"}] = restored["pending"]
    attach_and_recover(rebuilt, id)

    assert_receive {:lemieux_job, ^id,
                    {:session, ^session_id, {:tool_approval, %{id: "write-1"}}}}

    {:ok, current} = Jobs.get(rebuilt, id, :owner)
    assert current["epoch"] != waiting["epoch"]

    assert {:error, :stale_attempt} =
             Jobs.resolve(rebuilt, id, waiting["epoch"], session_id, "write-1", :allow, :owner)

    assert {:error, :unauthorized} =
             Jobs.resolve(rebuilt, id, current["epoch"], session_id, "write-1", :allow, :stranger)

    refute File.exists?(Path.join(context.dir, "approved.txt"))

    assert :ok =
             Jobs.resolve(rebuilt, id, current["epoch"], session_id, "write-1", :allow, :owner)

    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "completed"}}}
    assert File.read!(Path.join(context.dir, "approved.txt")) == "once"
    assert length(Scripted.requests(original)) == 1
    assert length(Scripted.requests(fresh)) == 1
    GenServer.stop(rebuilt)
  end

  test "unknown external effects block recovery; proven completion is consumed without repetition",
       context do
    tool = %HeldTool{owner: self(), path: Path.join(context.dir, "effects")}
    usage = %{"cost_usd" => 0.1}

    provider =
      Scripted.new([Scripted.tool_call("effect-1", "held", %{}, usage: usage)],
        estimated_cost_usd: 0.1
      )

    {:ok, manager} = host(context, provider, session_options: [tools: [tool]])

    {:ok, %{"id" => id} = job} =
      Jobs.submit(
        manager,
        intent(context, [{"limits", %{"max_requests" => 3, "max_cost_usd" => 1}}]),
        :owner
      )

    assert_receive {:entered, _task, _args}
    interrupt(context, manager, job)
    # A live owner loss can reach the ordinary unknown-result path before
    # the manager drains the session. Reconciliation must correct that view
    # without replacing event history or adding a second tool response.
    {:ok, entries} = Store.read(context.store, job["session_id"])
    parent = List.last(entries)

    unknown =
      Entry.new(
        :tool_result,
        %{
          "call_id" => "effect-1",
          "name" => "held",
          "output" => "external outcome unknown",
          "outcome" => "unknown",
          "error" => true
        },
        parent: parent,
        seq: parent.seq + 1
      )

    assert :ok = Store.append(context.store, job["session_id"], [unknown])
    fresh = Scripted.new([Scripted.complete("checked", usage: usage)], estimated_cost_usd: 0.1)
    {:ok, rebuilt} = host(context, fresh, session_options: [tools: [tool]])
    assert {:error, {:unresolved_effects, [key]}} = Jobs.recover(rebuilt, id, :owner)
    assert Scripted.requests(fresh) == []
    assert File.read!(tool.path) == "effect\n"

    assert {:error, :invalid_reconciliation} =
             Jobs.reconcile(rebuilt, id, key, %{"status" => "not_run"}, :owner)

    result = %{
      "call_id" => "effect-1",
      "name" => "held",
      "arguments" => %{},
      "output" => "effect finished",
      "error" => false,
      "outcome" => "success",
      "cost" => %{"usd" => 0.2}
    }

    assert {:error, :invalid_effect_reconciliation} =
             Jobs.reconcile(
               rebuilt,
               id,
               key,
               %{
                 "status" => "completed",
                 "result" => Map.put(result, "call_id", "another-call"),
                 "evidence" => "wrong receipt"
               },
               :owner
             )

    assert :ok =
             Jobs.reconcile(
               rebuilt,
               id,
               key,
               %{
                 "status" => "completed",
                 "result" => result,
                 "evidence" => "fixture filesystem receipt"
               },
               :owner
             )

    assert :ok =
             Jobs.reconcile(
               rebuilt,
               id,
               "budget",
               %{"spent_usd" => 0.3, "evidence" => "provider and tool receipts"},
               :owner
             )

    attach_and_recover(rebuilt, id)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "completed"}}}
    assert File.read!(tool.path) == "effect\n"
    refute_receive {:entered, _task, _args}, 50
    {:ok, completed} = Jobs.get(rebuilt, id, :owner)
    assert completed["budget"]["requests"] == 2
    assert_in_delta completed["budget"]["spent_usd"], 0.4, 0.000001
    [request] = Scripted.requests(fresh)

    assert Enum.any?(
             request.entries,
             &(&1.type == :system and
                 String.contains?(inspect(&1), "fixture filesystem receipt"))
           )

    {:ok, entries} = Store.read(context.store, job["session_id"])
    assert Enum.count(entries, &(&1.type == :tool_result)) == 1
    GenServer.stop(rebuilt)
  end

  test "safe interrupted readers retry through the current policy", context do
    tool = %HeldTool{owner: self(), class: "read"}
    provider = Scripted.new([Scripted.tool_call("read-1", "held", %{})])
    {:ok, manager} = host(context, provider, session_options: [tools: [tool]])
    {:ok, %{"id" => id} = job} = Jobs.submit(manager, intent(context), :owner)
    assert_receive {:entered, _task, _args}
    interrupt(context, manager, job)
    fresh = Scripted.new([Scripted.complete("safe")])
    owner = self()

    current_policy = fn call, _context ->
      send(owner, {:checked, call.id})
      :allow
    end

    options = [tools: [tool], hooks: [before_tool_call: current_policy]]
    {:ok, rebuilt} = host(context, fresh, session_options: options)
    attach_and_recover(rebuilt, id)
    assert_receive {:checked, "read-1"}
    assert_receive {:entered, task, %{}}
    send(task, :finish)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "completed"}}}
    assert length(Scripted.requests(fresh)) == 1
    GenServer.stop(rebuilt)
  end

  test "recovered questions require current authority and return to running", context do
    args = %{"question" => "Which file?", "options" => [%{"label" => "A"}, %{"label" => "B"}]}
    options = [tools: [Lemieux.Tools.AskUser], approval_timeout: :infinity]

    {manager, %{"id" => id, "session_id" => session} = job, _provider} =
      submit_observed(context, Scripted.tool_call("question-1", "ask_user", args), options)

    assert_receive {:lemieux_job, ^id, {:session, ^session, {:question, _question}}}
    {:ok, old} = Jobs.get(manager, id, :owner)
    assert old["status"] == "waiting_approval"
    interrupt(context, manager, job)
    owner = self()

    fresh =
      Scripted.new([
        fn request ->
          send(owner, {:answered_request, request})
          Scripted.delayed(60_000, Scripted.complete("held"))
        end
      ])

    {:ok, rebuilt} = host(context, fresh, session_options: options)
    attach_and_recover(rebuilt, id)
    assert_receive {:lemieux_job, ^id, {:session, ^session, {:question, _question}}}
    {:ok, current} = Jobs.get(rebuilt, id, :owner)

    assert {:error, :stale_attempt} =
             Jobs.answer(rebuilt, id, old["epoch"], session, "question-1", "A", :owner)

    assert {:error, :unauthorized} =
             Jobs.answer(rebuilt, id, current["epoch"], session, "question-1", "A", :stranger)

    assert :ok = Jobs.answer(rebuilt, id, current["epoch"], session, "question-1", "A", :owner)
    assert_receive {:answered_request, request}
    assert Enum.any?(request.entries, &(&1.type == :tool_result and &1.payload["output"] == "A"))
    assert {:ok, %{"status" => "running", "pending" => []}} = Jobs.get(rebuilt, id, :owner)
    assert :ok = Jobs.cancel(rebuilt, id, :owner)
    GenServer.stop(rebuilt)
  end

  defp schedule(context, manager) do
    later = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
    assert {:ok, job} = Jobs.submit(manager, intent(context, [{"run_at", later}]), :owner)
    {job, later}
  end

  test "queued jobs retain their schedule and fresh host authorization after restart", context do
    provider = Scripted.new([])
    {:ok, manager} = host(context, provider)
    {%{"id" => id}, later} = schedule(context, manager)
    GenServer.stop(manager)

    {:ok, restored} = host(context, provider, max_pending: 1, max_subscribers: 1)
    assert {:ok, [%{"id" => ^id, "status" => "queued"}]} = Jobs.list(restored, nil, :owner)
    assert {:error, :queue_full} = Jobs.submit(restored, intent(context), :owner)
    assert {:error, :invalid_subscriber} = Jobs.attach(restored, id, :not_a_pid, :owner)
    assert {:ok, snapshot} = Jobs.attach(restored, id, self(), :owner)
    assert {:ok, ^snapshot} = Jobs.attach(restored, id, self(), :owner)
    assert :ok = Jobs.detach(restored, id)
    assert :ok = Jobs.detach(restored, id)

    assert {:error, :unauthorized} = Jobs.list(restored)
    assert {:error, :unauthorized} = Jobs.effects(restored, id)
    assert {:error, :unauthorized} = Jobs.recover(restored, id)
    assert {:error, :unauthorized} = Jobs.answer(restored, id, "old", "s", "c", "answer")
    assert {:error, :unauthorized} = Jobs.resolve(restored, id, "old", "s", "c", :allow)
    assert {:error, :unauthorized} = Jobs.reconcile(restored, id, "budget", %{})
    assert {:error, :unauthorized} = Jobs.cancel(restored, id)
    assert {:error, :invalid_job_id} = Jobs.get(restored, nil, :owner)

    assert {:error, :invalid_cursor} =
             Jobs.effects(restored, id, String.duplicate("a", 201), :owner)

    assert {:ok, %{"status" => "queued", "intent" => %{"run_at" => ^later}}} =
             Jobs.get(restored, id, :owner)

    assert :ok = Jobs.cancel(restored, id, :owner)
    assert :ok = Jobs.cancel(restored, id, :owner)
    assert {:error, :stale_or_stopped_job} = Jobs.start({restored, id, "old"}, %{})
    assert {:error, :stale_receipt} = Jobs.finish({restored, id, "old"}, "late", %{})
    assert {:ok, []} = Jobs.effects(restored, id, nil, :owner)
    assert {:ok, %{"status" => "cancelled"}} = Jobs.get(restored, id, :owner)
    refute_received {:lemieux_job, ^id, {:status, %{"status" => "cancelled"}}}
    assert Scripted.requests(provider) == []
    GenServer.stop(restored)
  end

  test "a due job restored from the queue needs fresh host permission", context do
    provider = Scripted.new([])
    {:ok, manager} = host(context, provider)
    {%{"id" => id}, _later} = schedule(context, manager)
    GenServer.stop(manager)

    past = DateTime.utc_now() |> DateTime.add(-1) |> DateTime.to_iso8601()

    {:ok, _} =
      Journal.update(context.journal, "job-" <> id, &put_in(&1, ["intent", "run_at"], past))

    owner = self()

    authorize = fn
      :run, job, authority ->
        send(owner, {:dispatch, job["id"], authority})
        {:error, :fresh_authority_required}

      :read, _, :owner ->
        :ok
    end

    {:ok, rebuilt} = host(context, provider, authorize: authorize)
    assert_receive {:dispatch, ^id, nil}

    assert {:ok, %{"status" => "blocked", "failure" => ":fresh_authority_required"}} =
             Jobs.get(rebuilt, id, :owner)

    assert Scripted.requests(provider) == []
    GenServer.stop(rebuilt)
  end

  test "bad host factory results block only that job and release the worker slot", context do
    owner = self()

    factory = fn job ->
      send(owner, {:preparing, self(), job["id"]})

      receive do
        {:return, result} -> result
      after
        60_000 -> {:error, :fixture_expired}
      end
    end

    {:ok, manager} = host(context, nil, factory: factory, max_active: 1)

    for {result, reason} <- [
          {{:error, :host_busy}, ":host_busy"},
          {:unexpected, ":invalid_factory_result"},
          {{:ok, %{}}, ":invalid_factory_options"}
        ] do
      assert {:ok, %{"id" => id}} = Jobs.submit(manager, intent(context), :owner)
      assert_receive {:preparing, worker, ^id}
      assert {:ok, _} = Jobs.attach(manager, id, self(), :owner)
      send(worker, {:return, result})

      assert_receive {:lemieux_job, ^id,
                      {:status, %{"status" => "blocked", "failure" => ^reason}}}

      assert {:ok, []} = Jobs.effects(manager, id, nil, :owner)
    end

    GenServer.stop(manager)
  end

  test "queue bounds, scheduling and admission persist without dispatch", context do
    provider = Scripted.new([])
    {:ok, manager} = host(context, provider, max_pending: 1)
    {job, _later} = schedule(context, manager)
    assert {:error, :queue_full} = Jobs.submit(manager, intent(context), :owner)

    assert {:error, :invalid_job_intent} =
             Jobs.submit(manager, %{"prompt" => "unbounded"}, :owner)

    assert Scripted.requests(provider) == []
    assert :ok = Jobs.cancel(manager, job["id"], :owner)
    {:ok, cancelled} = Jobs.get(manager, job["id"], :owner)
    assert cancelled["status"] == "cancelled"
    GenServer.stop(manager)
  end

  @tag capture_log: true
  test "a receipt committed before a lost transcript append is repaired without another effect",
       context do
    paused = Map.put(context, :store, {PausedStore, %{store: context.store, owner: self()}})
    tool = %HeldTool{owner: self(), path: Path.join(context.dir, "effects"), hold?: false}
    provider = Scripted.new([Scripted.tool_call("effect-1", "held", %{})])
    {:ok, manager} = host(paused, provider, session_options: [tools: [tool]])
    {:ok, %{"id" => id}} = Jobs.submit(manager, intent(context), :owner)
    {:ok, _job} = Jobs.attach(manager, id, self(), :owner)
    assert_receive {:entered, _task, _args}
    assert_receive {:before_append, session}
    {:ok, effects} = Jobs.effects(manager, id, nil, :owner)

    assert Enum.any?(
             effects,
             &(&1.value["effect"]["kind"] == "tool" and &1.value["status"] == "completed")
           )

    Process.exit(session, :kill)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "interrupted"}}}
    GenServer.stop(manager)
    fresh = Scripted.new([Scripted.complete("recovered")])
    {:ok, rebuilt} = host(context, fresh, session_options: [tools: [tool]])
    attach_and_recover(rebuilt, id)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "completed"}}}
    assert File.read!(tool.path) == "effect\n"
    refute_receive {:entered, _task, _args}, 50
    [request] = Scripted.requests(fresh)

    assert Enum.any?(
             request.entries,
             &(&1.type == :tool_result and &1.payload["output"] == "effect finished")
           )

    GenServer.stop(rebuilt)
  end

  test "recovery respects the same pending queue bound as submission", context do
    authorize = fn
      :run, _job, :owner -> {:error, :fresh_authority_required}
      _action, _job, :owner -> :ok
      _action, _job, _authority -> {:error, :unauthorized}
    end

    provider = Scripted.new([])
    {:ok, manager} = host(context, provider, max_pending: 1, authorize: authorize)
    {:ok, %{"id" => id}} = Jobs.submit(manager, intent(context), :owner)
    {:ok, attached} = Jobs.attach(manager, id, self(), :owner)

    if attached["status"] != "blocked" do
      assert_receive {:lemieux_job, ^id, {:status, %{"status" => "blocked"}}}
    end

    schedule(context, manager)
    assert {:error, :queue_full} = Jobs.recover(manager, id, :owner)
    assert Scripted.requests(provider) == []
    GenServer.stop(manager)
  end

  test "slow preparation can be cancelled without blocking control or starting inference",
       context do
    owner = self()

    factory = fn _job ->
      send(owner, :preparing)

      receive do
        :finish -> {:error, :unused}
      end
    end

    {:ok, manager} = host(context, nil, factory: factory)
    {:ok, job} = Jobs.submit(manager, intent(context), :owner)
    assert_receive :preparing
    assert {:ok, %{"status" => "starting"}} = Jobs.get(manager, job["id"], :owner)
    assert :ok = Jobs.cancel(manager, job["id"], :owner)
    assert {:ok, %{"status" => "cancelled"}} = Jobs.get(manager, job["id"], :owner)
    assert {:ok, []} = Jobs.effects(manager, job["id"], nil, :owner)
    GenServer.stop(manager)
  end

  test "loss of a provider attempt retains admission and cannot silently retry", context do
    provider = held(:inference, "held", estimated_cost_usd: 0.3)

    {:ok, manager} = host(context, provider)

    {:ok, job} =
      Jobs.submit(
        manager,
        intent(context, [{"limits", %{"max_requests" => 2, "max_cost_usd" => 1}}]),
        :owner
      )

    assert_receive :inference
    interrupt(context, manager, job)
    fresh = Scripted.new([Scripted.complete("must not spend")], estimated_cost_usd: 0.3)
    {:ok, rebuilt} = host(context, fresh)
    {:ok, restored} = Jobs.get(rebuilt, job["id"], :owner)
    assert restored["budget"]["requests"] == 1
    assert restored["budget"]["reserved_usd"] == 0.3
    assert {:error, {:unresolved_effects, [_key]}} = Jobs.recover(rebuilt, job["id"], :owner)
    assert Scripted.requests(fresh) == []
    GenServer.stop(rebuilt)
  end

  test "the absolute job deadline stops work and refuses a terminal recovery", context do
    provider = held(:inference)

    {:ok, manager} = host(context, provider)
    {:ok, %{"id" => id}} = Jobs.submit(manager, intent(context), :owner)
    assert_receive :inference
    {:ok, _job} = Jobs.attach(manager, id, self(), :owner)
    past = DateTime.utc_now() |> DateTime.add(-1) |> DateTime.to_iso8601()

    {:ok, _record} =
      Journal.update(context.journal, "job-" <> id, &Map.put(&1, "deadline_at", past))

    send(manager, :poll)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "limited"}}}
    assert {:error, :not_interrupted} = Jobs.recover(manager, id, :owner)
    assert length(Scripted.requests(provider)) == 1
    GenServer.stop(manager)
  end

  test "recovery cannot reset an interrupted job's expired deadline", context do
    past = DateTime.utc_now() |> DateTime.add(-1) |> DateTime.to_iso8601()
    id = interrupted_job(context, %{"deadline_at" => past})
    provider = Scripted.new([Scripted.complete("must not run")])
    {:ok, manager} = host(context, provider)
    attach_and_recover(manager, id)

    assert_receive {:lemieux_job, ^id,
                    {:status, %{"status" => "limited", "deadline_at" => ^past}}}

    assert Scripted.requests(provider) == []
    GenServer.stop(manager)
  end

  defp intent(context, opts \\ []) do
    Map.merge(
      %{"prompt" => "fix the fixture", "cwd" => context.dir, "limits" => %{"max_requests" => 3}},
      Map.new(opts)
    )
  end

  test "intent is durable before dispatch; detach leaves the host owning execution", context do
    provider = held(:dispatched, "done")

    {:ok, manager} = host(context, provider)
    assert {:ok, job} = Jobs.submit(manager, intent(context), :owner)
    assert {:ok, record} = Journal.read(context.journal, "job-" <> job["id"])
    assert record.value["intent"]["prompt"] == "fix the fixture"
    assert_receive :dispatched
    assert {:ok, attached} = Jobs.attach(manager, job["id"], self(), :owner)
    assert attached["status"] == "running"
    assert :ok = Jobs.detach(manager, job["id"], self())
    assert {:ok, %{"status" => "running"}} = Jobs.get(manager, job["id"], :owner)
    assert {:error, :unauthorized} = Jobs.cancel(manager, job["id"], :stranger)
    assert :ok = Jobs.cancel(manager, job["id"], :owner)
    assert {:ok, cancelled} = Jobs.get(manager, job["id"], :owner)
    assert cancelled["status"] == "cancelled"
    GenServer.stop(manager)
  end

  @tag capture_log: true
  test "a completed provider receipt closes recovery without paying for another answer",
       context do
    paused =
      Map.put(
        context,
        :store,
        {PausedStore, %{store: context.store, owner: self(), pause_type: :assistant}}
      )

    provider =
      Scripted.new([Scripted.complete("already answered", usage: %{"cost_usd" => 0.1})],
        estimated_cost_usd: 0.1
      )

    {:ok, manager} = host(paused, provider)
    {:ok, %{"id" => id}} = Jobs.submit(manager, intent(context), :owner)
    {:ok, _job} = Jobs.attach(manager, id, self(), :owner)
    assert_receive {:before_append, session}
    Process.exit(session, :kill)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "interrupted"}}}
    GenServer.stop(manager)
    fresh = Scripted.new([])
    {:ok, rebuilt} = host(context, fresh)
    attach_and_recover(rebuilt, id)

    assert_receive {:lemieux_job, ^id,
                    {:status,
                     %{"status" => "completed", "result" => %{"text" => "already answered"}}}}

    assert Scripted.requests(fresh) == []
    GenServer.stop(rebuilt)
  end

  test "interrupted preparation recovers the submitted intent without inventing a request",
       context do
    owner = self()

    factory = fn _job ->
      send(owner, {:preparing, self()})

      receive do
        :finish -> {:error, :unused}
      end
    end

    {:ok, manager} = host(context, nil, factory: factory)
    {:ok, %{"id" => id} = job} = Jobs.submit(manager, intent(context), :owner)
    assert_receive {:preparing, preparation}
    monitor = Process.monitor(preparation)
    Process.unlink(manager)
    Process.exit(manager, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^preparation, _reason}

    # The new session can persist its header before recovery checks for
    # a prompt. Hold that first append until the manager sees the missing
    # transcript, then let the real store persist the whole turn.
    storage = %{
      owner: owner,
      store: context.store,
      pause_type: :session,
      runtime: context.runtime
    }

    fresh = Scripted.new([Scripted.complete("started from intent")])
    {:ok, rebuilt} = host(%{context | store: {PausedStore, storage}}, fresh)
    {:ok, restored} = Jobs.attach(rebuilt, id, self(), :owner)
    session = job["session_id"]
    assert restored["status"] == "interrupted"
    assert restored["budget"] == nil
    assert {:error, :not_found} = Store.read(context.store, session)
    assert :ok = Jobs.recover(rebuilt, id, :owner)

    assert_receive {:before_append, writer}
    assert_receive {:missing_transcript, ^rebuilt, ^session, ^writer}
    send(writer, :persist)

    # Recovery has to start a real request for the original session before
    # it can record the result. Observe those two durable steps separately.
    assert_receive {:lemieux_job, ^id, {:session, ^session, {:entry, %Entry{type: :request}}}}

    assert_receive {:lemieux_job, ^id,
                    {:status,
                     %{"status" => "completed", "result" => %{"text" => "started from intent"}}}}

    assert [request] = Scripted.requests(fresh)

    assert [%Entry{payload: %{"text" => "fix the fixture"}}] =
             Enum.filter(request.entries, &(&1.type == :user))

    GenServer.stop(rebuilt)
  end

  test "a replacement child provider inherits the job journal and remaining allowance", context do
    root_provider = held(:root_running, "held", estimated_cost_usd: 0.1)

    {:ok, manager} = host(context, root_provider)

    {:ok, job} =
      Jobs.submit(manager, intent(context, [{"limits", %{"max_requests" => 2}}]), :owner)

    assert_receive :root_running
    {:ok, root} = Lemieux.session(context.runtime, job["session_id"])

    child_provider =
      Scripted.new(
        [
          Scripted.complete(
            JSON.encode!(%{
              "answer" => "child",
              "findings" => [],
              "artifacts" => [],
              "uncertainties" => [],
              "coverage" => %{"searched" => ["fixture"], "skipped" => []}
            }),
            usage: %{"cost_usd" => 0.01}
          )
        ],
        estimated_cost_usd: 0.01
      )

    definition =
      Definition.new(
        id: "scout",
        description: "Read only fixture",
        system_prompt: "Read only",
        model: "test:child",
        tools: [],
        max_cost_usd: 0.1
      )

    task = Lemieux.Subagent.Task.new(objective: "inspect", snapshot: %{"git_commit" => "fixture"})

    assert {:ok, child} =
             Lemieux.Subagent.spawn(root, definition, task,
               max_cost_usd: 0.1,
               providers: %{"scout" => child_provider},
               progress: [assess: false]
             )

    assert {:ok, _result} = Lemieux.Subagent.await(child)
    {:ok, snapshot} = Jobs.get(manager, job["id"], :owner)
    assert snapshot["budget"]["requests"] == 2
    assert child.id in snapshot["sessions"]
    {:ok, records} = Jobs.effects(manager, job["id"], nil, :owner)

    assert Enum.any?(
             records,
             &(&1.value["effect"]["session_id"] == child.id and &1.value["status"] == "completed")
           )

    assert :ok = Jobs.cancel(manager, job["id"], :owner)
    GenServer.stop(manager)
  end

  test "repair validates all receipts before appending and indexes each session independently",
       context do
    job = %{"id" => "recover", "sessions" => ["root", "child"]}

    for session <- job["sessions"] do
      :ok = Store.append(context.store, session, [Entry.new(:user, %{"text" => "fixture"})])
    end

    for n <- 1..102 do
      session = if rem(n, 2) == 0, do: "root", else: "child"
      request = to_string(div(n - 1, 2))
      key = "effect-recover-" <> String.pad_leading(to_string(n), 3, "0")

      effect = %{
        "kind" => "provider",
        "session_id" => session,
        "purpose" => "turn",
        "request_id" => request
      }

      payload = %{"request_id" => request, "content" => [%{"type" => "text", "text" => session}]}
      result = %{"entries" => [%{"type" => "assistant", "payload" => payload}], "cost_usd" => 0.1}

      {:ok, _} =
        Journal.write(context.journal, key, 0, %{
          "effect" => effect,
          "started_at" => n,
          "status" => "completed",
          "result" => result
        })
    end

    unknown = "effect-recover-last"

    {:ok, _} =
      Journal.write(context.journal, unknown, 0, %{
        "status" => "started",
        "effect" => %{"kind" => "provider"}
      })

    assert {:error, {:unresolved_effects, [^unknown]}} =
             Recovery.repair(context.journal, job, context.store)

    assert {:ok, [%Entry{type: :user}]} = Store.read(context.store, "root")
    {:ok, _} = Journal.update(context.journal, unknown, &Map.put(&1, "status", "not_run"))

    assert {:error, :invalid_accounting} =
             Recovery.validate_cost(context.journal, "recover", 10.1)

    assert :ok = Recovery.validate_cost(context.journal, "recover", 10.2)
    assert :ok = Recovery.repair(context.journal, job, context.store)
    assert :ok = Recovery.repair(context.journal, job, context.store)

    for session <- job["sessions"] do
      {:ok, [_user | answers] = history} = Store.read(context.store, session)
      assert :ok = Lemieux.Transcript.validate(history)
      assert Enum.map(answers, & &1.payload["request_id"]) == Enum.map(0..50, &to_string/1)

      assert Enum.all?(
               answers,
               &(&1.payload["content"] == [%{"type" => "text", "text" => session}])
             )
    end
  end

  test "reused vendor call ids cannot consume another wave's completed receipt", context do
    tool = %HeldTool{owner: self(), class: "read"}

    provider =
      Scripted.new([
        Scripted.tool_call("same", "held", %{"wave" => 1}),
        Scripted.tool_call("same", "held", %{"wave" => 2})
      ])

    {:ok, manager} = host(context, provider, session_options: [tools: [tool]])
    {:ok, %{"id" => id} = job} = Jobs.submit(manager, intent(context), :owner)
    assert_receive {:entered, first, %{"wave" => 1}}
    send(first, :finish)
    assert_receive {:entered, _second, %{"wave" => 2}}
    interrupt(context, manager, job)
    fresh = Scripted.new([Scripted.complete("done")])
    {:ok, rebuilt} = host(context, fresh, session_options: [tools: [tool]])
    attach_and_recover(rebuilt, id)
    assert_receive {:entered, current, %{"wave" => 2}}
    send(current, :finish)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "completed"}}}
    GenServer.stop(rebuilt)
  end

  test "auxiliary inference is charged and its receipt never becomes a conversation answer",
       context do
    owner = self()

    root_provider =
      Scripted.new(
        [
          fn _ ->
            send(owner, {:root_running, self()})

            receive do
              :finish -> Scripted.complete("root finished", usage: %{"cost_usd" => 0.1})
            end
          end
        ],
        estimated_cost_usd: 0.1
      )

    {:ok, manager} = host(context, root_provider)
    {:ok, %{"id" => id} = job} = Jobs.submit(manager, intent(context), :owner)
    assert_receive {:root_running, caller}
    {:ok, root} = Lemieux.session(context.runtime, job["session_id"])
    budget = Lemieux.Session.delegation_context(root).job_budget

    judge =
      Scripted.new([Scripted.complete("auxiliary-only", usage: %{"cost_usd" => 0.2})],
        estimated_cost_usd: 0.2
      )

    request = %Lemieux.Request{model: "test:judge", entries: [], tools: []}
    assert :ok = Lemieux.JobBudget.run(budget, judge, request, fn _event -> :ok end)
    {:ok, before_stop} = Jobs.get(manager, id, :owner)
    assert before_stop["budget"]["requests"] == 2
    assert before_stop["budget"]["spent_usd"] == 0.2
    assert {:ok, effects} = Jobs.effects(manager, id, nil, :owner)

    assert Enum.any?(
             effects,
             &match?(
               %{
                 value: %{
                   "status" => "completed",
                   "effect" => %{"kind" => "provider", "purpose" => "auxiliary"}
                 }
               },
               &1
             )
           )

    {:ok, _} = Jobs.attach(manager, id, self(), :owner)
    send(caller, :finish)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "completed"}}}
    {:ok, stored} = Journal.read(context.journal, "job-" <> id)
    assert :ok = Recovery.repair(context.journal, stored.value, context.store)
    {:ok, entries} = Lemieux.Store.read(context.store, job["session_id"])

    refute Enum.any?(
             entries,
             &(&1.type == :assistant and
                 &1.payload["content"] == [%{"type" => "text", "text" => "auxiliary-only"}])
           )

    GenServer.stop(manager)
  end

  test "slow observers detach without acquiring ownership or cancelling the job", context do
    provider = held(:running)

    {:ok, manager} = host(context, provider, max_subscribers: 1)
    {:ok, %{"id" => id} = job} = Jobs.submit(manager, intent(context), :owner)
    assert_receive :running

    observer =
      spawn(fn ->
        receive do
          :finish -> :ok
        end
      end)

    {:ok, _job} = Jobs.attach(manager, id, observer, :owner)
    assert {:error, :observer_limit} = Jobs.attach(manager, id, self(), :owner)
    Enum.each(1..300, &send(observer, {:queued, &1}))
    send(manager, {:lemieux, job["session_id"], {:text_delta, "fixture", "progress"}})
    assert {:ok, %{"status" => "running"}} = Jobs.get(manager, id, :owner)
    assert {:ok, _job} = Jobs.attach(manager, id, self(), :owner)
    monitor = Process.monitor(observer)
    send(observer, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^observer, :normal}
    assert :ok = Jobs.cancel(manager, id, :owner)
    GenServer.stop(manager)
  end

  test "completed results survive a rebuilt host and never run again", context do
    response = Scripted.complete("reviewable", usage: %{"cost_usd" => 0.1})
    {manager, %{"id" => id} = job, provider} = submit_observed(context, response)
    assert_receive {:lemieux_job, ^id, {:status, %{"status" => "completed"}}}
    GenServer.stop(manager)
    {:ok, rebuilt} = host(context, provider)
    assert {:ok, result} = Jobs.get(rebuilt, id, :owner)
    assert result["result"]["text"] == "reviewable"
    assert result["result"]["session_id"] == job["session_id"]
    assert length(Scripted.requests(provider)) == 1
    assert {:error, :not_interrupted} = Jobs.recover(rebuilt, id, :owner)
    GenServer.stop(rebuilt)
  end

  @tag capture_log: true
  test "a session or budget exiting before finished or stop_job does not crash the manager",
       context do
    provider = held([:first_running, :second_running])

    {:ok, manager} = host(context, provider)
    {:ok, first} = Jobs.submit(manager, intent(context), :owner)
    assert_receive :first_running

    first_id = first["id"]
    %{session: session, budget: budget} = :sys.get_state(manager).active[first_id]
    session_ref = Process.monitor(session)
    budget_ref = Process.monitor(budget)

    :sys.suspend(manager)
    send(manager, {:lemieux, first["session_id"], {:finished, :stop}})
    Process.exit(budget, :kill)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^budget_ref, :process, ^budget, :killed}
    assert_receive {:DOWN, ^session_ref, :process, ^session, :killed}
    :sys.resume(manager)

    assert {:ok, %{"status" => "completed"}} = Jobs.get(manager, first_id, :owner)

    {:ok, second} = Jobs.submit(manager, intent(context), :owner)
    assert_receive :second_running
    second_id = second["id"]
    %{budget: second_budget} = :sys.get_state(manager).active[second_id]
    LemieuxTest.Sync.kill_and_wait(second_budget)

    assert :ok = Jobs.cancel(manager, second_id, :owner)
    assert {:ok, %{"status" => "cancelled"}} = Jobs.get(manager, second_id, :owner)
    GenServer.stop(manager)
  end

  defp held(events, answer \\ "held", opts \\ []) do
    owner = self()

    script =
      for event <- List.wrap(events) do
        fn _ ->
          send(owner, event)
          Scripted.delayed(60_000, Scripted.complete(answer))
        end
      end

    Scripted.new(script, opts)
  end
end
