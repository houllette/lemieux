defmodule Lemieux.CLI.TeamRunTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Agent.Team.Board
  alias Lemieux.CLI.{Options, ProviderMux, Runtime}
  alias Lemieux.Extensions.A2UI
  alias Lemieux.Extensions.Workspace.Discovery
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias LemieuxTest.{GitFixture, Paths, SessionFixtures}

  defmodule ReasoningProvider do
    @behaviour Lemieux.Provider
    @impl true
    defdelegate run(agent, request, emit), to: Scripted
    @impl true
    def reasoning_efforts(_agent, "worker:deep"), do: ["low", "high"]
    def reasoning_efforts(_, _), do: []
  end

  @moduletag :tmp_dir
  setup_all do
    GitFixture.seed(%{"root.txt" => "preserve\n"})
  end

  setup {SessionFixtures, :runtime}

  setup ctx do
    %{root: GitFixture.checkout(ctx, "project")}
  end

  defp config(ctx) do
    profiles = %{
      "writer" => %{"model" => "worker:deep", "reasoning_effort" => "high"},
      "researcher" => %{"model" => "worker:evidence"}
    }

    Paths.write_config(ctx.tmp_dir, %{
      "teams" => %{"profiles" => profiles},
      "permissions" => Map.get(ctx, :permissions, %{})
    })
  end

  defp start(ctx, leader, worker, interactive? \\ false) do
    {:ok, options} =
      Options.parse(["--config", config(ctx), "--no-sandbox", "--team", "--model", "test:lead"])

    {Scripted, agent} = worker
    provider = ProviderMux.new([{"worker", {ReasoningProvider, agent}}], leader)
    {:ok, workspace} = Discovery.discover(ctx.root, personal?: false, bundled_skills?: false)

    {:ok, session} =
      Runtime.start_session(options,
        provider: provider,
        workspace: workspace,
        interactive?: interactive?,
        a2ui: interactive?,
        supervisor: ctx.runtime,
        cwd: ctx.root,
        store: ctx.store,
        state_dir: Path.join(ctx.tmp_dir, "state")
      )

    session
  end

  defp spawn_writer(path) do
    Scripted.tool_call("open", "team_write", %{
      "action" => "spawn",
      "task" => "Add the assigned data file",
      "name" => "data",
      "paths" => [path]
    })
  end

  defp wait_for_team, do: Scripted.tool_call("wait", "team", %{"action" => "wait"})

  defp spawn_reader,
    do: Scripted.tool_call("read-it", "team", %{"action" => "spawn", "task" => "Check the limit"})

  defp review, do: Scripted.tool_call("review", "team", %{"action" => "review", "name" => "data"})

  defp integrate(request) do
    page = request.entries |> Enum.reverse() |> Enum.find(&(&1.type == :tool_result))

    case JSON.decode(page.payload["output"]) do
      {:ok, %{"digest" => digest, "next_offset" => nil}} ->
        Scripted.tool_call("integrate", "team_write", %{
          "action" => "integrate",
          "digests" => [%{"name" => "data", "digest" => digest}]
        })

      _ ->
        Scripted.complete("review failed")
    end
  end

  defp write(path, id \\ "write"),
    do: Scripted.tool_call(id, "write", %{"path" => path, "content" => "[1,2]\n"})

  defp results(session) do
    for entry <- Session.snapshot(session).entries,
        entry.type == :tool_result,
        do: {entry.payload["error"], entry.payload["output"]}
  end

  test "host hooks at preparation or start preserve the lead's inbox and acknowledgement", ctx do
    hook = fn req, _ ->
      {:ok, %{req | params: Keyword.put(req.params, :temperature, 0.125)}}
    end

    hooks = [hooks: [prepare_next_turn: hook]]

    {:ok, options} =
      Options.parse(["--config", config(ctx), "--no-sandbox", "--team", "--model", "test:lead"])

    for {early, late} <- [{hooks, []}, {[], hooks}] do
      lead = Scripted.new([spawn_reader(), wait_for_team(), Scripted.complete("done")])
      worker = Scripted.new([Scripted.complete("Limit verified")])

      host = [
        provider: ProviderMux.new([{"worker", worker}], lead),
        supervisor: ctx.runtime,
        cwd: ctx.root,
        store: ctx.store
      ]

      {:ok, prepared} = Runtime.prepare(options, host ++ early)
      {:ok, session} = Runtime.start(prepared, late)
      assert {:ok, %{stop_reason: :stop}} = Session.await(session, "Check the limit")
      requests = Scripted.requests(lead)
      assert Enum.all?(requests, &(&1.params[:temperature] == 0.125))

      assert [inbox] =
               for(req <- requests, e <- req.entries, e.payload["source"] == "team", do: e)

      assert inbox.payload["text"] =~ "Limit verified"
      assert {:ok, %{"id" => team}} = Team.snapshot(session)
      board = Board.restore(Session.id(session), team, Session.snapshot(session).entries)
      assert Board.cursor(board, "lead") == 1
      assert :ok = Team.stop(session)
      GenServer.stop(session)
    end
  end

  test "only the lead receives the host's output contract when a teammate uses a different route",
       ctx do
    path = Path.join(ctx.tmp_dir, "schema.json")
    schema = %{"type" => "object", "description" => "Lead-only output marker"}
    File.write!(path, JSON.encode!(schema))

    leader =
      Scripted.new([
        spawn_reader(),
        wait_for_team(),
        Scripted.complete(~s({"ok":true}))
      ])

    worker = Scripted.new([Scripted.complete("Limit verified")])
    provider = ProviderMux.new([{"worker", worker}], leader)

    args = [
      "run",
      "--team",
      "--config",
      config(ctx),
      "--model",
      "test:lead",
      "--no-sandbox",
      "--output-format",
      "json",
      "--output-schema",
      path,
      "Investigate"
    ]

    result =
      LemieuxTest.CLI.lmx(args,
        provider: provider,
        supervisor: ctx.runtime,
        store: ctx.store,
        cwd: ctx.root,
        stdin_terminal?: true
      )

    assert result.status == :ok
    assert JSON.decode!(result.stdout)["structured_result"]["status"] == "validated"
    assert [first | _] = Scripted.requests(leader)
    assert first.system =~ schema["description"]
    assert [request] = Scripted.requests(worker)
    assert request.model == "worker:evidence"
    refute request.system =~ schema["description"]
  end

  test "a terminal teammate never receives the lead's drawing catalog or repairs a report", ctx do
    leader = Scripted.new([spawn_reader(), wait_for_team(), Scripted.complete("done")])
    bad_drawing = File.read!("test/fixtures/a2ui/invalid_chart_sampler.md")
    worker = Scripted.new([Scripted.complete(bad_drawing), Scripted.complete("unneeded repair")])
    session = start(ctx, leader, worker, true)
    assert {:ok, %{stop_reason: :stop}} = Session.await(session, "Investigate")
    assert [first | _] = Scripted.requests(leader)
    assert first.system =~ A2UI.catalog_id()
    assert [request] = Scripted.requests(worker)
    refute request.system =~ A2UI.catalog_id()

    assert {:ok, %{"messages" => [%{"kind" => "result", "text" => ^bad_drawing}]}} =
             Team.snapshot(session)

    assert :ok = Team.stop(session)
    GenServer.stop(session)
  end

  test "a writer must receive the lead's discovered path guidance before writing in a lease",
       ctx do
    rule =
      Paths.write(ctx.root, ".claude/rules/data.md", "---\npaths: sample.json\n---\nKeep sorted.")

    Paths.write(ctx.root, ".claude/rules/root.md", "---\npaths: root.txt\n---\nOther guidance.")

    leader =
      Scripted.new([
        spawn_writer("sample.json"),
        wait_for_team(),
        review(),
        Scripted.complete("done")
      ])

    worker =
      Scripted.new([
        write("sample.json"),
        write("sample.json", "retry"),
        Scripted.complete("added")
      ])

    session = start(ctx, leader, worker)
    File.write!(rule, "---\npaths: sample.json\n---\nNew and undiscovered.")

    assert {:ok, %{stop_reason: :stop}} = Session.await(session, "Write the sample.")
    assert [first, second, third] = Scripted.requests(worker)
    refute first.system =~ "Keep sorted."
    assert second.system =~ "Keep sorted."
    refute second.system =~ "Other guidance."
    refute second.system =~ "New and undiscovered."

    assert [{"write", "denied"}, {"retry", "success"}] ==
             for(
               entry <- third.entries,
               entry.type == :tool_result,
               do: {entry.payload["call_id"], entry.payload["outcome"]}
             )

    assert [{false, _}, {false, _}, {false, page}] = results(session)
    assert JSON.decode!(page)["paths"] == ["sample.json"]
    refute File.exists?(Path.join(ctx.root, "sample.json"))
    assert :ok = Team.stop(session)
    GenServer.stop(session)
  end

  test "the rule activation receipt never excuses a later host denial with the same call id",
       ctx do
    Paths.write(ctx.root, ".claude/rules/data.md", "---\npaths: data/**\n---\nKeep sorted.")
    File.mkdir_p!(Path.join(ctx.root, "data"))

    permissions = %{"deny" => ["Write(data/private.json)"]}

    leader =
      Scripted.new([
        spawn_writer("data/"),
        wait_for_team(),
        review(),
        Scripted.complete("Review failed"),
        Scripted.complete("No changes applied")
      ])

    worker =
      Scripted.new([
        write("data/sample.json"),
        write("data/sample.json", "retry"),
        write("data/private.json"),
        Scripted.complete("Public sample only")
      ])

    session = start(Map.put(ctx, :permissions, permissions), leader, worker)
    assert {:ok, %{stop_reason: :stop}} = Session.await(session, "Write the public sample.")
    assert [_, _, _, last] = Scripted.requests(worker)

    assert [activation, denial] =
             for(
               entry <- last.entries,
               entry.type == :tool_result,
               entry.payload["call_id"] == "write",
               do: entry.payload
             )

    assert activation["outcome"] == "denied"
    assert activation["receipt"]["reported"]["workspace_rules"] == "activated"
    assert denial["outcome"] == "denied"
    assert denial["output"] =~ "Write(data/private.json)"
    refute denial["receipt"]
    assert [{false, _}, {false, _}, {true, "Team: failed_effect"}] = results(session)
    assert :ok = Team.stop(session)
    GenServer.stop(session)
  end

  test "a team lead dispatches a different provider, reviews bytes and accepts an exact digest",
       ctx do
    leader =
      Scripted.new([
        spawn_writer("sample.json"),
        wait_for_team(),
        review(),
        &integrate/1,
        Scripted.complete("done")
      ])

    worker =
      Scripted.new([
        write("sample.json"),
        Scripted.complete("Added data", usage: %{"input_tokens" => 7, "output_tokens" => 4})
      ])

    session = start(ctx, leader, worker)
    assert {:ok, %{stop_reason: :stop}} = Session.await(session, "Add the sample with a team.")
    assert [{false, _}, {false, _}, {false, page}, {false, receipt}] = results(session)
    assert page =~ "+[1,2]"
    assert JSON.decode!(receipt)["status"] == "integrated"
    assert File.read!(Path.join(ctx.root, "sample.json")) == "[1,2]\n"
    assert File.read!(Path.join(ctx.root, "root.txt")) == "preserve\n"
    assert [first, _] = Scripted.requests(worker)
    assert first.model == "worker:deep"
    assert first.params[:reasoning_effort] == "high"
    assert Enum.map(first.tools, &Lemieux.Tool.name/1) == ~w(read write edit team)

    assert {:ok, %{"members" => [%{"status" => "integrated", "session_id" => id}]}} =
             Team.roster(session)

    assert :error = Lemieux.session(ctx.runtime, id)
    assert Session.snapshot(session).usage.delegated["input_tokens"] == 7
    assert Session.budget(session).job.requests == 7
    assert :ok = Team.stop(session)
    GenServer.stop(session)
  end
end
