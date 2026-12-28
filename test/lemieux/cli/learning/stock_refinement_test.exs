defmodule Lemieux.CLI.Learning.StockRefinementTest do
  use ExUnit.Case, async: false
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Learning.Loop
  alias Lemieux.CLI.Learning.QualificationHost
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.Contract
  alias Lemieux.JobBudget
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Tool
  @moduletag :tmp_dir
  @moduletag skip: System.get_env("LEMIEUX_TEST_CONTAINERS") != "1"
  @moduletag timeout: :timer.minutes(3)
  @guidance "\nInspect the implementation, repair the cause, and run the unchanged verification command."

  setup %{tmp_dir: dir} do
    cwd = LemieuxTest.Paths.git_root!(dir, "workspace")
    File.write!(Path.join(cwd, "value"), "broken")
    File.write!(Path.join(cwd, "Makefile"), "test:\n\t@test \"$$(cat value)\" = fixed\n")

    options = options(:run, Path.join(dir, "personal"))
    supervisor = :"stock_refinement_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: supervisor})

    host = [
      cwd: cwd,
      supervisor: supervisor,
      store: JSONL.new(Path.join(dir, "sessions")),
      params: [max_tokens: 8192],
      max_requests: 16,
      max_turns: 16
    ]

    %{options: options, host: host, cwd: cwd}
  end

  defp options(command, home) do
    {:ok, options} =
      Options.parse(
        [
          "--config",
          "none",
          "--model",
          "test:model",
          "--no-delegate",
          "--no-web-fetch",
          "--no-project-mcp",
          "--no-sandbox",
          "--permission-mode",
          "off"
        ],
        command: command
      )

    options = %{options | config: %Config{settings: %{}}}
    put_in(options.host.state_dir, home)
  end

  test "ordinary CLI and interactive assembly probe, apply, retain and undo one bounded refinement",
       ctx do
    for command <- [:run, :tui] do
      interactive = command == :tui
      home = ctx.options.host.state_dir <> "-#{interactive}"
      options = options(command, home)
      assert options.host.agent_memory == if(interactive, do: :session, else: :off)
      File.write!(Path.join(ctx.cwd, "value"), "broken")

      training =
        Scripted.new([
          Scripted.tool_call("fail", "bash", %{"command" => "make test"}, usage: usage()),
          Scripted.complete("failure observed", usage: usage())
        ])

      {:ok, first} =
        Runtime.start_session(
          options,
          Keyword.merge(ctx.host, provider: training, interactive?: interactive)
        )

      assert {:ok, _} = Session.await(first, "Investigate the failing test", timeout: :infinity)
      assert Enum.any?(Session.catalog(first), &(Tool.name(&1) == "agent_memory")) == interactive
      GenServer.stop(first)
      assert File.read!(Path.join(ctx.cwd, "value")) == "broken"

      provider = Scripted.new(List.duplicate(&respond/1, 100))

      {:ok, second} =
        Runtime.start_session(
          options,
          Keyword.merge(ctx.host,
            provider: provider,
            interactive?: interactive,
            job_limits: [max_requests: 192],
            deadline_ms: 120_000
          )
        )

      assert {:ok, _} =
               Session.await(second, "Investigate the recurring failing test", timeout: :infinity)

      requests = Scripted.requests(provider)
      assert Enum.any?(requests, &String.contains?(&1.system, "harness proposer"))
      assert Enum.any?(requests, &String.contains?(&1.system, @guidance))
      assert File.read!(Path.join(ctx.cwd, "value")) == "fixed"
      assert {:ok, info} = Loop.inspect(home, ctx.cwd)
      assert info["last"]["action"] == "task_local_refinement"
      assert info["learning_requests"] > 0
      assert info["learning_requests"] <= 48
      assert info["last"]["phase"] == "prepared"
      assert info["last"]["refinement"]["decision"] == "proposed"
      assert info["last"]["qualification"] == "task_local_command_only"
      assert Session.budget(second).job.requests <= 192
      assert Session.snapshot(second).usage.total["input_tokens"] == length(requests) * 2

      assert {:ok, %{value: %{"complete" => true, "slots" => slots}}} =
               Session.document(second, "lmx.learning.refinement")

      assert is_integer(slots) and is_integer(info["learning_requests"])
      assert slots >= info["learning_requests"]
      GenServer.stop(second)

      verify_transfer(ctx, options, interactive)
      assert Lemieux.sessions(ctx.host[:supervisor]) == []
    end
  end

  defp verify_transfer(ctx, options, interactive) do
    home = options.host.state_dir
    value = LemieuxTest.Paths.file!(ctx.cwd, "value", "broken")
    related = "Repair the next failing make test"
    host = Keyword.put(ctx.host, :interactive?, interactive)

    [unrelated] = follow_up(options, host, "Make a summary of the release notes")
    refute unrelated.system =~ "Prior scoped experience"

    assert :ok = Loop.set_enabled(home, ctx.cwd, false)
    [withheld] = follow_up(options, host, related)
    refute withheld.system =~ String.trim(@guidance)
    assert File.read!(value) == "broken"
    assert :ok = Loop.set_enabled(home, ctx.cwd, true)

    [first | rest] = follow_up(options, host, related)
    assert first.system =~ "Prior scoped experience"
    assert first.system =~ String.trim(@guidance)
    refute first.system =~ "Portable baseline"
    refute first.system =~ @guidance
    assert first.system =~ ~s("transfer":"unassessed")
    assert File.read!(value) == "fixed"
    assert {_, 0} = System.cmd("make", ["test"], cd: ctx.cwd)

    assert Enum.any?(List.last(rest).entries, fn entry ->
             entry.type == :tool_result and entry.payload["call_id"] == "verify-repair" and
               entry.payload["error"] != true
           end)

    assert {:ok, info} = Loop.inspect(home, ctx.cwd)
    assert info["last"]["action"] == "task_local_context"
    assert info["last"]["learning_requests"] == 0
    assert info["delivery"]["outcome"] == "delivered"
    assert info["delivery"]["guidance_count"] == 1
    assert :ok = Loop.undo(home, ctx.cwd)
    assert {:ok, undone} = Loop.inspect(home, ctx.cwd)
    assert [_ | _] = undone["blocked"]
    File.write!(value, "broken")
    [withdrawn] = follow_up(options, host, related)
    refute withdrawn.system =~ String.trim(@guidance)
    assert File.read!(value) == "broken"
  end

  # The third task has no experiment allowance. Its only way to decide on a
  # repair is the actual note visible at the provider boundary.
  defp follow_up(options, host, prompt) do
    response = fn request ->
      if request.system =~ String.trim(@guidance),
        do: guided(request),
        else: Scripted.complete("ordinary", usage: usage())
    end

    provider = Scripted.new(List.duplicate(response, 5))
    {:ok, session} = Runtime.start_session(options, Keyword.put(host, :provider, provider))
    assert {:ok, _} = Session.await(session, prompt, timeout: :infinity)
    GenServer.stop(session)
    Scripted.requests(provider)
  end

  @tag capture_log: true
  test "cancelling the stop-hook experiment kills its provider and leaves a recovery intent",
       ctx do
    owner = self()

    provider =
      Scripted.new([
        Scripted.tool_call("fail", "bash", %{"command" => "make test"}, usage: usage()),
        Scripted.complete("observed", usage: usage()),
        fn _request ->
          send(owner, {:probe_running, self()})
          Process.sleep(60_000)
          Scripted.complete("late", usage: usage())
        end
      ])

    {:ok, session} =
      Runtime.start_session(
        ctx.options,
        Keyword.merge(ctx.host, provider: provider, job_limits: [max_requests: 192])
      )

    id = LemieuxTest.SessionFixtures.begin_turn(session, "Investigate the failing test")

    assert_receive {:lemieux, ^id,
                    {:entry,
                     %{
                       type: :extension_state,
                       payload: %{
                         "namespace" => "lmx.learning.refinement",
                         "value" => %{"complete" => false}
                       }
                     }}}

    assert_receive {:probe_running, request}
    monitor = Process.monitor(request)
    assert :ok = Session.cancel(session)
    assert_receive {:DOWN, ^monitor, :process, ^request, _reason}
    assert_receive {:lemieux, ^id, {:finished, :cancelled}}

    assert {:ok, %{value: %{"complete" => false}}} =
             Session.document(session, "lmx.learning.refinement")

    GenServer.stop(session)
    assert length(Scripted.requests(provider)) == 3
    assert File.read!(Path.join(ctx.cwd, "value")) == "broken"
  end

  test "reopening task-local work cannot reset a job's consumed learning allocation", ctx do
    provider =
      Scripted.new([
        Scripted.tool_call("fail", "bash", %{"command" => "make test"}, usage: usage()),
        Scripted.complete("observed", usage: usage())
      ])

    {:ok, session} =
      Runtime.start_session(
        ctx.options,
        Keyword.merge(ctx.host, provider: provider, job_limits: [max_requests: 192])
      )

    ledger = Session.delegation_context(session).job_budget
    assert {:ok, lease} = JobBudget.reserve(ledger, nil, 32)
    assert :ok = JobBudget.settle(ledger, lease, nil)

    assert {:ok, _} =
             Session.put_document(session, "lmx.learning.refinement", 0, %{
               "complete" => true,
               "slots" => 32,
               "prompts" => ["prior-task"]
             })

    assert {:ok, _} = Session.await(session, "Investigate the failing test", timeout: :infinity)
    assert length(Scripted.requests(provider)) == 2
    assert Session.budget(session).job.requests == 34
    assert {:ok, info} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    assert info["last"]["reason"] == "insufficient_frozen_experiment_allowance"
    GenServer.stop(session)
  end

  test "absolute path permission rules cannot lose their meaning in a copied workspace", ctx do
    options = ctx.options

    options =
      put_in(options.config.settings["permissions"], %{
        "deny" => ["Read(" <> Path.join(ctx.cwd, "value") <> ")"]
      })

    options = put_in(options.host.permission_mode, "full_auto")

    provider =
      Scripted.new([
        Scripted.tool_call("fail", "bash", %{"command" => "make test"}, usage: usage()),
        Scripted.complete("observed", usage: usage())
      ])

    {:ok, session} =
      Runtime.start_session(
        options,
        Keyword.merge(ctx.host, provider: provider, job_limits: [max_requests: 192])
      )

    assert {:ok, _} = Session.await(session, "Investigate the failing test", timeout: :infinity)
    assert length(Scripted.requests(provider)) == 2
    assert File.read!(Path.join(ctx.cwd, "value")) == "broken"
    GenServer.stop(session)
  end

  defp respond(request) do
    turns = Enum.count(request.entries, &(&1.type == :assistant))

    cond do
      String.contains?(request.system, "harness proposer") ->
        propose(request, turns)

      String.contains?(request.system, @guidance) ->
        guided(request)

      turns == 0 ->
        Scripted.tool_call("verify", "bash", %{"command" => "make test"}, usage: usage())

      true ->
        Scripted.complete("done", usage: usage())
    end
  end

  defp guided(request) do
    results = Enum.filter(request.entries, &(&1.type == :tool_result))

    cond do
      not Enum.any?(results, &(&1.payload["name"] == "read")) ->
        Scripted.tool_call("read-value", "read", %{"path" => "value"}, usage: usage())

      not Enum.any?(results, &(&1.payload["name"] == "write")) ->
        Scripted.tool_call("write-value", "write", %{"path" => "value", "content" => "fixed"},
          usage: usage()
        )

      not Enum.any?(results, &(&1.payload["call_id"] == "verify-repair")) ->
        Scripted.tool_call("verify-repair", "bash", %{"command" => "make test"}, usage: usage())

      true ->
        Scripted.complete("verified", usage: usage())
    end
  end

  defp propose(_request, 0),
    do:
      Scripted.tool_call("evidence", "read", %{"path" => "evidence/operator.json"},
        usage: usage()
      )

  defp propose(request, 1) do
    assert Enum.any?(request.entries, fn entry ->
             entry.type == :tool_result and
               String.contains?(entry.payload["output"] || "", "Prior scoped experience")
           end)

    profile =
      QualificationHost.baseline("test:model", "default", 4)
      |> update_in(["options", "system"], &(&1 <> @guidance))

    Scripted.tool_call(
      "profile",
      "write",
      %{"path" => "proposal/profile.json", "content" => Contract.encode!(profile)},
      usage: usage()
    )
  end

  defp propose(request, 2) do
    text = Enum.map_join(request.entries, "\n", &JSON.encode!(&1.payload))
    [id] = Regex.run(~r/ordinary-[a-f0-9]{24}/, text)

    manifest = %{
      "rationale" => "Prior captured verification motivates this bounded hypothesis.",
      "hypothesis" => "Explicit verification guidance improves the replay.",
      "targeted_cluster" => nil,
      "mechanism" => "missing_verification",
      "changed_paths" => ["options.system"],
      "predicted_fixes" => [id],
      "predicted_at_risk" => []
    }

    Scripted.tool_call(
      "manifest",
      "write",
      %{"path" => "proposal/manifest.json", "content" => JSON.encode!(manifest)},
      usage: usage()
    )
  end

  defp propose(_request, _turn), do: Scripted.complete("proposed", usage: usage())
  defp usage, do: %{"input_tokens" => 2, "output_tokens" => 2}
end
