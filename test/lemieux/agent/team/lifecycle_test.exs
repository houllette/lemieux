defmodule Lemieux.Agent.Team.LifecycleTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Clock.Manual
  alias Lemieux.Context
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Usage
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  setup ctx do
    {parent, _} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir)
    %{parent: parent}
  end

  defp start(ctx, name, opts \\ [], attrs \\ %{}) do
    attrs =
      Map.merge(%{"action" => "spawn", "name" => name, "task" => "Investigate #{name}"}, attrs)

    Team.command(ctx.parent, attrs, opts)
  end

  defp wait(ctx, opts \\ %{}) do
    assert {:ok, value} = Team.command(ctx.parent, Map.merge(%{"action" => "wait"}, opts))
    value
  end

  defp held(test) do
    fn request ->
      send(test, {:responding, self(), request})

      receive do
        {:answer, text} -> Scripted.complete(text)
      after
        60_000 -> Scripted.error(:unanswered)
      end
    end
  end

  test "a retained reader reports a pending approval without reading the protected content",
       ctx do
    path = Path.join(ctx.tmp_dir, "needs-approval.txt")
    File.write!(path, "PRIVATE_FIXTURE")
    owner = self()

    hook = fn %{name: "read"} = call, _ ->
      send(owner, {:requested, call.id})
      :pending
    end

    {lead, _} =
      SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir, hooks: [before_tool_call: hook])

    reader =
      Scripted.new([
        Scripted.tool_call("pending", "read", %{"path" => "needs-approval.txt"}),
        Scripted.complete("Reader is blocked")
      ])

    opts = [providers: %{"researcher" => reader}]
    ctx = %{ctx | parent: lead}
    assert {:ok, %{"session_id" => id}} = start(ctx, "reader", opts)
    assert_receive {:requested, "pending"}
    assert %{"members" => [%{"result" => "Reader is blocked"}]} = wait(ctx)

    assert [_, after_denial] = Scripted.requests(reader)
    result = Enum.find(after_denial.entries, &(&1.type == :tool_result))
    assert result.payload["error"]
    assert result.payload["output"] =~ "No unattended approval"
    refute result.payload["output"] =~ "PRIVATE_FIXTURE"
    assert {:ok, %{pending: []}} = Team.inspect_member(lead, "reader", id)
    assert {:ok, %{"status" => "stopped"}} = Team.command(lead, %{"action" => "stop"})
  end

  test "a named profile can lower the request limit but cannot override the team ceiling", ctx do
    for {team_limit, profile_limit} <- [{3, 1}, {1, 3}] do
      provider = Scripted.new([Scripted.complete("Evidence"), Scripted.complete("Over budget")])
      profile = %{"max_requests" => profile_limit}
      settings = %{"max_requests" => team_limit, "profiles" => %{"researcher" => profile}}
      opts = [settings: settings, providers: %{"researcher" => provider}]

      assert {:ok, _} = start(ctx, "reader", opts)
      assert %{"tasks" => [%{"status" => "reported"}]} = wait(ctx)
      attrs = %{"action" => "assign", "name" => "reader", "task" => "Double check"}
      assert {:ok, _} = Team.command(ctx.parent, attrs)

      assert %{
               "tasks" => [%{"status" => "reported"}, %{"status" => "failed"}],
               "members" => [%{"result" => result}]
             } = wait(ctx)

      assert result =~ "request limit"
      assert [_] = Scripted.requests(provider)
      assert :ok = Team.stop(ctx.parent)
    end
  end

  test "pause holds ready tasks, status waiters release, and a freed slot respects dependencies",
       ctx do
    provider = Scripted.new([held(self()), held(self()), Scripted.complete("third")])

    opts = [
      providers: %{"researcher" => provider},
      settings: %{"max_active" => 1, "max_members" => 3}
    ]

    assert {:ok, %{"task_id" => "t2"}} = start(ctx, "alpha", opts, %{"task_id" => "t2"})
    assert_receive {:responding, alpha, _}

    assert {:ok, %{"task_id" => "t1", "status" => "queued"}} =
             start(ctx, "beta", [], %{"dependencies" => ["t2"]})

    assert {:ok, %{"status" => "queued"}} = start(ctx, "gamma")
    assert {:error, :member_limit} = start(ctx, "delta")
    assert {:error, :duplicate_member} = start(ctx, "beta")
    assert %{"timed_out" => true, "revision" => revision} = wait(ctx, %{"timeout_ms" => 0})
    assert :ok = Team.pause(ctx.parent)

    assert %{"timed_out" => false, "status" => "paused"} =
             wait(ctx, %{"until" => "change", "after" => revision})

    send(alpha, {:answer, "first"})
    assert %{"status" => "paused"} = wait(ctx)
    assert [_] = Scripted.requests(provider)
    assert :ok = Team.resume(ctx.parent)

    assert_receive {:responding, beta, request}
    assert request.system =~ "You are beta"
    send(beta, {:answer, "second"})
    assert %{"tasks" => tasks, "members" => members} = wait(ctx)
    assert Enum.map(tasks, & &1["status"]) == ["reported", "reported", "reported"]
    assert Enum.map(members, & &1["result"]) == ["first", "second", "third"]
    assert :ok = Team.stop(ctx.parent)
    assert {:ok, %{"status" => "stopped", "members" => history}} = Team.roster(ctx.parent)
    assert Enum.all?(history, &(&1["status"] == "closed"))
  end

  test "a wake that loses its grant while waiting for a slot leaves the reader cancellable",
       ctx do
    provider = Scripted.new([Scripted.complete("Evidence"), held(self())])
    grant = start_supervised!({Agent, fn -> :ok end})

    authorize = fn
      :dispatch, %{name: "reader"} -> Agent.get(grant, & &1)
      _, _ -> :ok
    end

    opts = [
      providers: %{"researcher" => provider},
      settings: %{"max_active" => 1},
      authorize: authorize
    ]

    assert {:ok, %{"session_id" => id}} = start(ctx, "reader", opts)
    assert %{"members" => [%{"receipt" => receipt}]} = wait(ctx)
    assert {:ok, _} = start(ctx, "busy")
    assert_receive {:responding, busy, _}
    assert :ok = Team.message(ctx.parent, "reader", "Check again", id)
    assert {:ok, %{"tasks" => [_, _, %{"status" => "queued"}]}} = Team.roster(ctx.parent)
    Agent.update(grant, fn _ -> :deny end)
    send(busy, {:answer, "Finished"})

    assert %{
             "status" => "paused",
             "members" => [
               _,
               %{"receipt" => ^receipt, "status" => "queued", "result" => "Evidence"}
             ],
             "tasks" => [_, _, %{"status" => "queued"}]
           } = wait(ctx)

    assert {:error, :stale_member} = Team.cancel_member(ctx.parent, "reader", "old")
    assert :ok = Team.cancel_member(ctx.parent, "reader", id)
    assert %{"tasks" => [_, _, %{"status" => "cancelled"}]} = wait(ctx)
    assert [_, _] = Scripted.requests(provider)
    assert :ok = Team.stop(ctx.parent)
  end

  test "assigning a follow-up reports its queued status separately from the active member", ctx do
    provider = Scripted.new([held(self()), Scripted.complete("follow-up")])
    assert {:ok, _} = start(ctx, "reader", providers: %{"researcher" => provider})
    assert_receive {:responding, first, _}
    assignment = %{"action" => "assign", "name" => "reader", "task" => "Follow up"}

    assert {:ok, %{"task_id" => id, "status" => "queued", "member_status" => "running"}} =
             Team.command(ctx.parent, assignment)

    assert {:ok, %{"tasks" => [_, %{"id" => ^id, "status" => "queued"}]}} =
             Team.roster(ctx.parent)

    send(first, {:answer, "first"})

    assert %{"tasks" => [%{"status" => "reported"}, %{"id" => ^id, "status" => "reported"}]} =
             wait(ctx)

    assert :ok = Team.stop(ctx.parent)
  end

  test "a tool preamble or partial assistant entry cannot stand in for a missing report", ctx do
    status = Scripted.tool_call("inspect", "team", %{"action" => "status"})
    partial = %{"partial" => true, "content" => [%{"type" => "text", "text" => "unfinished"}]}

    provider =
      Scripted.new([
        [{:text_delta, "I will check"} | status],
        [{:done, :stop}],
        [{:message, partial}, {:done, :stop}]
      ])

    assert {:ok, _} = start(ctx, "reader", providers: %{"researcher" => provider})
    assert %{"tasks" => [%{"status" => "failed"}]} = wait(ctx)
    assert {:ok, _} = start(ctx, "reviewer")
    assert %{"tasks" => [_, %{"status" => "failed"}]} = wait(ctx)
    assert [_, _, _] = Scripted.requests(provider)
    assert {:ok, %{"messages" => [first, second]}} = Team.snapshot(ctx.parent)

    for message <- [first, second] do
      assert message["kind"] == "blocked"
      assert message["text"] == "Member finished without a report."
    end

    assert :ok = Team.stop(ctx.parent)
  end

  test "a swarm never advertises or allocates work with already blocked prerequisites", ctx do
    provider = Scripted.new([held(self()), Scripted.complete("available")])
    opts = [providers: %{"researcher" => provider}, settings: %{"mode" => "swarm"}]
    assert {:ok, %{"task_id" => first, "session_id" => id}} = start(ctx, "reader", opts)
    assert_receive {:responding, _, _}
    offer = %{"action" => "offer", "task" => "Follow up", "dependencies" => [first]}
    assert {:ok, %{"task_id" => second, "status" => "pending"}} = Team.command(ctx.parent, offer)
    assert :ok = Team.cancel_member(ctx.parent, "reader", id)
    assert {:error, :blocked_dependency} = Team.command(ctx.parent, offer)
    assert {:error, :blocked_dependency} = start(ctx, "later", [], %{"dependencies" => [second]})

    assert {:ok, %{"tasks" => tasks, "members" => [_], "messages" => [%{"task_id" => ^second}]}} =
             Team.snapshot(ctx.parent)

    assert Enum.map(tasks, & &1["status"]) == ~w(cancelled blocked)
    assert {:ok, _} = start(ctx, "later")
    assert %{"members" => [%{"status" => "idle"}, _]} = wait(ctx)

    assert {:error, :blocked_dependency} =
             Team.command(ctx.parent, %{
               "action" => "assign",
               "name" => "later",
               "task_id" => second
             })

    assert :ok = Team.stop(ctx.parent)
  end

  test "a dead worker blocks dependents, releases capacity, and cannot issue nested grants",
       ctx do
    provider = Scripted.new([held(self()), Scripted.complete("replanned")])
    opts = [providers: %{"researcher" => provider}]
    assert {:ok, %{"task_id" => task_id, "session_id" => id}} = start(ctx, "reader", opts)
    assert_receive {:responding, _, _}
    assert {:ok, child} = Lemieux.session(ctx.runtime, id)
    assert {:error, :delegated_parent} = Team.command(child, %{"action" => "spawn"})

    assert {:ok, %{"status" => "queued"}} =
             start(ctx, "later", [], %{"dependencies" => [task_id]})

    assert {:error, :invalid_dependencies} =
             start(ctx, "phantom", [], %{"dependencies" => ["unknown"]})

    Process.exit(child, :kill)
    assert %{"tasks" => [%{"status" => "failed"}, %{"status" => "blocked"}]} = wait(ctx)

    assert {:ok, _} =
             Team.command(ctx.parent, %{
               "action" => "assign",
               "name" => "later",
               "task" => "Try independent evidence"
             })

    assert %{
             "members" => [%{"name" => "later", "result" => "replanned"}, %{"status" => "failed"}]
           } = wait(ctx)

    assert {:error, :unknown_member} = Team.cancel_member(ctx.parent, "reader", id)
    assert :ok = Team.stop(ctx.parent)
  end

  test "explicit controls reject stale identities and parent cancellation releases a stuck worker",
       ctx do
    provider = Scripted.new([held(self()), held(self())])

    assert {:ok, %{"session_id" => id}} =
             start(ctx, "one", providers: %{"researcher" => provider})

    assert_receive {:responding, first, _}
    assert {:error, :stale_member} = Team.message(ctx.parent, "one", "do not send", "wrong")
    assert {:error, :stale_member} = Team.inspect_member(ctx.parent, "one", "wrong")
    assert {:error, :stale_member} = Team.cancel_member(ctx.parent, "one", "wrong")
    first_ref = Process.monitor(first)
    assert :ok = Team.cancel_member(ctx.parent, "one", id)
    assert_receive {:DOWN, ^first_ref, :process, ^first, _}
    assert %{"members" => [%{"status" => "cancelled"}]} = wait(ctx)
    assert {:ok, _} = start(ctx, "two")
    assert_receive {:responding, second, _}
    second_ref = Process.monitor(second)
    assert {:ok, server} = Team.lookup(ctx.runtime, Session.id(ctx.parent))
    ref = Process.monitor(server)
    Session.cancel(ctx.parent)
    assert_receive {:DOWN, ^second_ref, :process, ^second, _}
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}
    assert {:ok, %{"status" => "stopped"}} = Team.snapshot(ctx.parent)
  end

  test "authorization finishing after the deadline cannot dispatch a prompt", ctx do
    clock = start_supervised!(Manual)
    provider = Scripted.new([Scripted.complete("unreachable")])
    test = self()

    authorize = fn
      :dispatch, _ ->
        send(test, {:dispatching, self()})
        Manual.advance(clock, 50)
        :ok

      _, _ ->
        :ok
    end

    assert {:ok, %{"status" => "failed"}} =
             start(ctx, "slow",
               clock: clock,
               authorize: authorize,
               settings: %{"timeout_ms" => 50},
               providers: %{"researcher" => provider}
             )

    assert_receive {:dispatching, pid}
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert {:ok, %{"status" => "expired"}} = Team.roster(ctx.parent)
    assert [] == Scripted.requests(provider)
  end

  test "unmetered, measured and interrupted requests contribute one receipt apiece", ctx do
    usage = %{"input_tokens" => 7, "output_tokens" => 4, "cost_usd" => 0.23}

    provider =
      Scripted.new([
        Scripted.complete("first"),
        Scripted.complete("second", usage: usage),
        held(self())
      ])

    assert {:ok, %{"session_id" => id}} =
             start(ctx, "worker", providers: %{"researcher" => provider})

    assert %{"members" => [%{"usage" => counters}]} = wait(ctx)
    assert counters["requests"] == 1
    assert is_nil(counters["cost_usd"])
    refute Usage.reported?(counters)

    assign = %{"action" => "assign", "name" => "worker", "task" => "Verify the result"}
    assert {:ok, _} = Team.command(ctx.parent, assign)
    assert %{"members" => [%{"usage" => %{"input_tokens" => 7}}]} = wait(ctx)
    assert {:ok, _} = Team.command(ctx.parent, assign)
    assert_receive {:responding, _, _}
    assert :ok = Team.cancel_member(ctx.parent, "worker", id)
    assert %{"members" => [%{"usage" => final}]} = wait(ctx)
    assert final["requests"] == 3
    assert :ok = Team.stop(ctx.parent)
    assert [first, second, last] = Context.delegated_usages(Session.snapshot(ctx.parent).entries)
    refute Usage.reported?(first)
    assert Usage.reported?(second)
    refute Usage.reported?(last)
    assert second["cost_usd"] == 0.23
    assert final["cost_usd"] == nil
    assert final["input_tokens"] == 7
  end

  test "the absolute team clock includes paused time and release never restarts the coordinator",
       ctx do
    clock = start_supervised!(Manual)
    provider = Scripted.new([held(self())])

    assert {:ok, _} =
             start(ctx, "reader",
               clock: clock,
               settings: %{"timeout_ms" => 500},
               providers: %{"researcher" => provider}
             )

    assert_receive {:responding, _, _}
    assert :ok = Team.pause(ctx.parent)
    {:ok, server} = Team.lookup(ctx.runtime, Session.id(ctx.parent))
    ref = Process.monitor(server)
    Manual.advance(clock, 500)
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}
    assert {:error, :no_team} = Team.resume(ctx.parent)
    assert {:ok, %{"status" => "expired"}} = Team.snapshot(ctx.parent)
  end

  test "a coordinator crash leaves readable interrupted history without replay or borrowed access",
       ctx do
    provider = Scripted.new([held(self())])

    assert {:ok, %{"session_id" => id}} =
             start(ctx, "reader", providers: %{"researcher" => provider})

    assert_receive {:responding, _, _}
    assert :ok = Team.message(ctx.parent, "reader", "one last item")
    {:ok, child} = Lemieux.session(ctx.runtime, id)
    ref = Process.monitor(child)
    {:ok, server} = Team.lookup(ctx.runtime, Session.id(ctx.parent))
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^ref, :process, ^child, _}

    assert {:ok,
            %{
              "status" => "interrupted",
              "messages" => [%{"text" => "one last item"}],
              "tasks" => [%{"status" => "interrupted"}]
            }} = Team.snapshot(ctx.parent)

    assert {:error, :no_team} = Team.inspect_member(ctx.parent, "reader", id)
    assert [_] = Scripted.requests(provider)
  end

  test "lead session allowances are shared with concurrent workers and survive team retirement",
       ctx do
    {parent, _} = SessionFixtures.start_session(ctx, [], job_limits: [max_requests: 1])
    ctx = %{ctx | parent: parent}
    provider = Scripted.new([held(self()), Scripted.complete("unreachable")])
    assert {:ok, _} = start(ctx, "first", providers: %{"researcher" => provider})
    assert_receive {:responding, worker, _}
    assert {:ok, _} = start(ctx, "second")
    send(worker, {:answer, "first"})
    assert %{"tasks" => [%{"status" => "reported"}, %{"status" => "failed"}]} = wait(ctx)
    assert [_] = Scripted.requests(provider)
    assert :ok = Team.stop(parent)
    assert Session.budget(parent).job.requests == 1

    assert {:ok, %{"member" => "member1"}} =
             Team.command(parent, %{"action" => "spawn", "task" => "Revisit"},
               providers: %{"researcher" => provider}
             )

    assert %{"tasks" => [%{"status" => "failed"}]} = wait(ctx)
    assert [_] = Scripted.requests(provider)
    assert :ok = Team.stop(parent)
  end
end
