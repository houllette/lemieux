defmodule Lemieux.Agent.Team.IntegrationTest do
  # Serialize the Git-heavy fixtures. Writers and cancellation still race within each case.
  use ExUnit.Case, async: true, group: :team_worktrees

  alias Lemieux.Agent.Team
  alias Lemieux.Extensions.Team.Tool
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias LemieuxTest.{GitFixture, Sync, TeamIntegrationJournal, WriterFixtures}

  @moduletag :tmp_dir

  setup_all do
    GitFixture.seed(%{"original.txt" => "original\n"})
  end

  setup {WriterFixtures, :workspace}

  test "a late operator stop retains the committed receipt and closes both writers", ctx do
    {server, args} = reviewed(ctx, ["one", "two"])
    {integration, worker} = integrating(ctx, args)
    workspace = :sys.get_state(server).workspace

    :ok = :sys.suspend(server)

    stop =
      try do
        request = :gen_server.send_request(server, {:host, ctx.parent, :stop})
        Sync.state(workspace, &is_nil(&1.transaction), fn -> send(worker, :approve) end)
        request
      after
        :sys.resume(server)
      end

    assert {:reply, :ok} = :gen_server.receive_response(stop, :infinity)

    assert {:ok, %{"transaction_id" => id, "paths" => ["one.txt", "two.txt"]}} =
             Task.await(integration, :infinity)

    assert {:ok, %{"status" => "stopped", "members" => members}} = Team.roster(ctx.parent)
    assert length(members) == 2

    for member <- members do
      assert member["status"] == "integrated"
      assert member["transaction_id"] == id
      assert member["digest"] == accepted(args)[member["name"]]
      refute member["preserved_digest"]
      refute member["cleanup"]
      assert File.read!(Path.join(ctx.root, member["name"] <> ".txt")) == member["name"]
    end
  end

  test "stopping during the primary check rolls back before returning", ctx do
    {_server, args} = reviewed(ctx, ["one"])
    {integration, worker} = integrating(ctx, args)
    assert :ok = Team.stop(ctx.parent)
    assert {:error, :cancelled} = Task.await(integration, :infinity)
    refute Process.alive?(worker)
    refute File.exists?(Path.join(ctx.root, "one.txt"))

    assert {:ok, %{"id" => team_id, "members" => [%{"status" => "closed"} = member]}} =
             Team.roster(ctx.parent)

    refute member["cleanup"]
    assert digest = member["preserved_digest"]
    manifest = Path.join([ctx.tmp_dir, "team", team_id, "artifacts", digest <> ".manifest.json"])

    assert %{"digest" => ^digest, "verification" => %{"status" => "unverified"}} =
             File.read!(manifest) |> JSON.decode!()
  end

  test "unrelated peers can exchange evidence while reviewed writers stay frozen", ctx do
    {server, args} = reviewed(ctx, ["one", "other"])
    other = :sys.get_state(server).sessions["other"]
    {integration, worker} = integrating(ctx, Map.update!(args, "digests", &Enum.take(&1, 1)))
    subscribe = %{"action" => "subscribe", "topic" => "checks"}
    assert {:ok, _} = Team.member(server, other, subscribe)

    post = %{"action" => "message", "topic" => "checks", "text" => "Candidate passed."}
    assert {:ok, _} = Team.command(ctx.parent, post)

    assert {:ok, %{"messages" => [%{"text" => "Candidate passed."}]}} =
             Team.member(server, other, %{"action" => "inbox"})

    assert {:error, :integrating} = Team.message(ctx.parent, "one", "Revise during integration")

    assert {:ok, _} =
             Team.member(server, other, %{
               "action" => "message",
               "to" => "lead",
               "text" => "Checks confirmed."
             })

    send(worker, :approve)
    assert {:ok, %{"status" => "integrated"}} = Task.await(integration, :infinity)
    assert {:ok, %{"messages" => inbox}} = Team.command(ctx.parent, %{"action" => "inbox"})
    assert List.last(inbox)["text"] == "Checks confirmed."
    assert :ok = Team.stop(ctx.parent)
  end

  test "an uncaptured lease stays on disk and the retired roster calls for inspection", ctx do
    {server, _} = reviewed(ctx, ["one"])
    member = :sys.get_state(server).sessions["one"]
    cwd = Session.info(member).cwd
    path = Path.join(cwd, "outside.txt")
    File.write!(path, "independent edit")

    assert :ok = Team.stop(ctx.parent)
    assert {:ok, %{"members" => [closed]}} = Team.roster(ctx.parent)
    assert closed["cleanup"] == "inspection_required"
    refute closed["preserved_digest"]
    refute Process.alive?(member)
    assert File.read!(path) == "independent edit"
  end

  test "a lost workspace can be replaced on a fresh assignment without restarting the team",
       ctx do
    provider =
      Scripted.new([
        Scripted.complete("No patch yet."),
        Scripted.tool_call("write", "write", %{"path" => "next.txt", "content" => "new"}),
        Scripted.complete("Fresh patch.")
      ])

    opts = [
      providers: %{
        "writer" => provider,
        "researcher" => Scripted.new([Scripted.complete("Evidence.")])
      },
      workspace: [directory: Path.join(ctx.tmp_dir, "team")]
    ]

    reader = %{"action" => "spawn", "name" => "reader", "task" => "Review"}
    first = %{"action" => "spawn", "name" => "old", "task" => "Draft", "paths" => ["next.txt"]}
    assert {:ok, %{"session_id" => reader_id}} = Team.command(ctx.parent, reader, opts)
    assert {:ok, _} = Team.command(ctx.parent, first)
    assert {:ok, %{"timed_out" => false}} = Team.command(ctx.parent, %{"action" => "wait"})
    assert {:ok, server} = Team.lookup(ctx.runtime, Session.id(ctx.parent))
    workspace = :sys.get_state(server).workspace
    custody = :sys.get_state(workspace).custody
    monitor = Sync.monitor(custody)
    Sync.kill_and_wait(workspace)
    assert_receive {:DOWN, ^monitor, :process, ^custody, _reason}
    Sync.state(server, &(&1.members["old"]["status"] == "failed"))
    assert [_] = Scripted.requests(provider)
    assert {:ok, _} = Team.command(ctx.parent, %{first | "name" => "fresh"})
    assert {:ok, %{"timed_out" => false}} = Team.command(ctx.parent, %{"action" => "wait"})

    assert {:ok, %{"paths" => ["next.txt"]}} =
             Team.command(ctx.parent, %{"action" => "review", "name" => "fresh"})

    assert {:ok, %{id: ^reader_id}} = Team.inspect_member(ctx.parent, "reader", reader_id)
    assert :ok = Team.stop(ctx.parent)
  end

  test "the lead can recover from a lost caller and accept the same reviewed patch", ctx do
    {server, args} = reviewed(ctx, ["one"])
    {integration, worker} = integrating(ctx, args)
    Task.shutdown(integration, :brutal_kill)
    Sync.state(server, &is_nil(&1.transaction))
    refute Process.alive?(worker)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    {retry, next} = integrating(ctx, args)
    send(next, :approve)
    assert {:ok, %{"status" => "integrated"}} = Task.await(retry, :infinity)
    assert File.read!(Path.join(ctx.root, "one.txt")) == "one"
    assert :ok = Team.stop(ctx.parent)
  end

  test "the tool names a blocked transaction without disclosing the host failure", ctx do
    {_server, args} = reviewed(ctx, ["one"])
    {:ok, policy} = Team.Policy.new(workspace: [directory: ctx.tmp_dir])
    tool = %Tool{role: :writer, policy: policy}
    call = fn -> Tool.run(tool, args, %{session: ctx.parent}) end
    integration = Task.async(call)
    worker = applied(args)
    path = Path.join(ctx.root, "one.txt")
    File.write!(path, "external edit")
    send(worker, :fail)
    assert {:error, blocked} = Task.await(integration, :infinity)
    assert [id] = Regex.run(~r/transaction-[A-Z0-9]{26}/, blocked)
    assert blocked =~ "recover"
    refute blocked =~ "private failure"
    assert {:error, pending} = call.()
    assert pending =~ id
    assert File.read!(path) == "external edit"
    assert :ok = Team.stop(ctx.parent)
    assert {:ok, %{"members" => [%{"recovery_id" => ^id}]}} = Team.roster(ctx.parent)
  end

  test "a review fitting the text budget stays complete without duplicate structured evidence",
       ctx do
    reviewed(ctx, ["one"], false)
    {:ok, policy} = Team.Policy.new(workspace: [directory: ctx.tmp_dir])
    tool = %Tool{role: :lead, policy: policy}
    attrs = %{"action" => "review", "name" => "one"}
    assert {:ok, page} = Team.command(ctx.parent, attrs)
    expected = JSON.encode!(page)
    limit = byte_size(expected)
    context = %{session: ctx.parent, tool_output_bytes: limit}
    result = Tool.run(tool, attrs, context)
    assert {:ok, output} = Lemieux.Tool.collect_result(result, fn _ -> :ok end, limit)
    assert output.model_text == expected
    assert :ok = Team.stop(ctx.parent)
  end

  test "the exact path metadata must fit both output limits before changing the checkout", ctx do
    {_server, args} = reviewed(ctx, ["one"], false)
    {:ok, policy} = Team.Policy.new(workspace: [directory: ctx.tmp_dir])
    tool = %Tool{role: :writer, policy: policy}
    metadata = %{"workspace_changes" => ["one.txt"]}
    limit = byte_size(JSON.encode!(%{"metadata" => metadata}))
    descriptor = %{"runtime" => %{"max_output_bytes" => limit - 1}}
    context = %{session: ctx.parent, tool_output_bytes: 128, tool_descriptor: descriptor}
    path = Path.join(ctx.root, "one.txt")
    assert {:error, reason} = Tool.run(tool, args, context)
    assert reason =~ "output limit"
    refute File.exists?(path)

    assert {:error, _} =
             Tool.run(tool, args, %{session: ctx.parent, tool_output_bytes: limit - 1})

    refute File.exists?(path)
    result = Tool.run(tool, args, %{session: ctx.parent, tool_output_bytes: limit})
    assert {:ok, output} = Lemieux.Tool.collect_result(result, fn _ -> :ok end, limit)
    assert output.metadata == metadata
    assert File.read!(path) == "one"
    assert :ok = Team.stop(ctx.parent)
  end

  defp accepted(args), do: Map.new(args["digests"], &{&1["name"], &1["digest"]})

  defp reviewed(ctx, names, hold? \\ true) do
    owner = self()

    checks = fn cwd ->
      if cwd == ctx.root do
        send(owner, {:applied, self()})

        receive do
          :approve -> {:ok, %{"status" => "passed", "check" => "primary"}}
          :fail -> {:error, "private failure"}
        after
          60_000 -> {:error, :expired}
        end
      else
        send(owner, {:candidate, self()})
        {:ok, %{"status" => "passed", "check" => "candidate"}}
      end
    end

    providers =
      Map.new(names, fn name ->
        script = [
          Scripted.tool_call("create", "write", %{"path" => name <> ".txt", "content" => name}),
          Scripted.complete("Ready.")
        ]

        {name, Scripted.new(script)}
      end)

    opts = [
      providers: providers,
      settings: %{"profiles" => Map.new(names, &{&1, %{"writer" => true}})},
      workspace: [directory: Path.join(ctx.tmp_dir, "team"), checks: if(hold?, do: checks)]
    ]

    for name <- names do
      path = name <> ".txt"

      attrs = %{
        "action" => "spawn",
        "task" => "Write " <> path,
        "paths" => [path],
        "name" => name,
        "profile" => name
      }

      assert {:ok, _} = Team.command(ctx.parent, attrs, opts)
    end

    assert {:ok, %{"timed_out" => false}} = Team.command(ctx.parent, %{"action" => "wait"})
    assert {:ok, server} = Team.lookup(ctx.runtime, Session.id(ctx.parent))

    digests =
      for name <- names do
        assert {:ok, %{"digest" => digest}} =
                 Team.command(ctx.parent, %{"action" => "review", "name" => name})

        %{"name" => name, "digest" => digest}
      end

    if hold?, do: TeamIntegrationJournal.observe(:sys.get_state(server).workspace)
    {server, %{"action" => "integrate", "digests" => digests}}
  end

  defp integrating(ctx, args) do
    integration = Task.async(fn -> Team.command(ctx.parent, args) end)
    worker = applied(args)
    assert File.read!(Path.join(ctx.root, "one.txt")) == "one"
    {integration, worker}
  end

  defp applied(args) do
    worker = TeamIntegrationJournal.candidate(length(args["digests"]))
    assert_receive {:candidate, ^worker}
    assert_receive {:prepared, ^worker}
    assert_receive {:applied, ^worker}
    worker
  end
end
