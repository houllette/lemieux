defmodule Lemieux.CLI.Learning.LoopTest do
  use ExUnit.Case, async: true
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Learning.Loop
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Extensions.Capture
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias LemieuxTest.Paths
  @moduletag :tmp_dir

  defmodule Withhold do
    @behaviour Lemieux.Extension
    @impl true
    def apply(harness, _) do
      Lemieux.Harness.append_hooks(harness,
        prepare_next_turn: fn request, _ ->
          base = request.system |> String.split("\n\nPrior scoped experience") |> hd()
          {:ok, %{request | system: base}}
        end
      )
    end
  end

  setup %{tmp_dir: dir} do
    cwd = Paths.git_root!(dir, "workspace")
    File.write!(Path.join(cwd, "value"), "broken")
    File.write!(Path.join(cwd, "Makefile"), "test:\n\t@test \"$$(cat value)\" = fixed\n")

    {:ok, options} =
      Options.parse([
        "--no-delegate",
        "--no-web-fetch",
        "--no-project-mcp",
        "--no-sandbox",
        "--permission-mode",
        "off"
      ])

    # The assertions depend on captured evidence. Keep the disk-backed test
    # within the supported budget under concurrent tests on a busy machine.
    options = %{options | config: %Config{settings: %{"capture" => %{"timeout_ms" => 2_000}}}}
    options = put_in(options.host.state_dir, Path.join(dir, "personal"))

    supervisor = LemieuxTest.SessionFixtures.new_runtime()
    host = [cwd: cwd, supervisor: supervisor, store: JSONL.new(Path.join(dir, "sessions"))]
    %{options: options, host: host, cwd: cwd}
  end

  test "stock headless and interactive assembly reuse the first task's recovery without extra requests",
       ctx do
    for interactive <- [false, true] do
      File.write!(Path.join(ctx.cwd, "value"), "broken")

      first =
        Scripted.new([
          Scripted.tool_call("fail", "bash", %{"command" => "make test"}),
          Scripted.tool_call("read", "read", %{"path" => "value"}),
          Scripted.tool_call("fix", "write", %{"path" => "value", "content" => "fixed"}),
          Scripted.tool_call("pass", "bash", %{"command" => "make test"}),
          Scripted.complete("fixed")
        ])

      run(ctx, first, "Fix the failing test", interactive)
      assert length(Scripted.requests(first)) == 5

      second =
        Scripted.new([
          fn request ->
            Scripted.complete(
              if request.system =~ "Prior scoped experience",
                do: "I will check the recurring verification failure first",
                else: "No experience received"
            )
          end
        ])

      run(ctx, second, "Investigate the next failing test", interactive)
      assert [request] = Scripted.requests(second)
      assert request.system =~ "Prior scoped experience"
      assert request.system =~ "make test"
      assert request.system =~ "unconfirmed"
      assert request.system =~ "observed_exit_statuses"
      assert request.system =~ "[2,0]"
      refute request.system =~ "evidence_file"
      assert {:ok, status} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
      assert is_integer(status["retained"]) and status["retained"] >= 1
      assert status["last"]["action"] == "task_local_context"
      assert status["last"]["learning_requests"] == 0
      assert status["last"]["exposure_sha256"]
      assert status["delivery"]["outcome"] == "delivered"
      assert status["delivery"]["request_id"] == request.context.request_id
      added_bytes = status["delivery"]["added_bytes"]
      assert is_integer(added_bytes) and added_bytes > 0
      assert status["delivery"]["guidance_count"] == 0
      refute JSON.encode!(status["delivery"]) =~ "make test"
      assert %{message: message} = inspect_command(ctx)
      assert message =~ "recall delivered"
      refute message =~ "task_local_context"
      assert message =~ "#{status["delivery"]["added_bytes"]} bytes"
      refute message =~ "make test"
      assert second_result = List.last(Scripted.requests(second)).system
      assert String.contains?(second_result, "Observed verification_recovery")
    end
  end

  test "a common verb from the old command alone does not make a task relevant", ctx do
    train(ctx)
    provider = Scripted.new([Scripted.complete("summary")])
    run(ctx, provider, "Make a release summary", false)
    [request] = Scripted.requests(provider)
    refute request.system =~ "Prior scoped experience"
    assert %{message: message} = inspect_command(ctx)
    assert message =~ "recall abstained"
    refute message =~ "abstained · recall abstained"
  end

  test "fresh default permission handles can recall in the same sandbox but not under a changed policy",
       ctx do
    %{options: options} = ctx
    options = put_in(options.host.sandbox, nil)
    options = put_in(options.host.permission_mode, "auto")
    ctx = %{ctx | options: options}
    {:ok, prepared} = Runtime.prepare(options, Keyword.put(ctx.host, :provider, Scripted.new([])))

    if Sandbox.sandboxed?(prepared.harness.environment) do
      train(ctx)
      provider = Scripted.new([Scripted.complete("answer")])
      run(ctx, provider, "Investigate the next failing test", false)
      assert [request] = Scripted.requests(provider)
      assert request.system =~ "Prior scoped experience"

      changed = put_in(ctx.options.host.permission_mode, "read_only")
      denied = Scripted.new([Scripted.complete("ordinary")])
      run(changed, denied, "Investigate the next failing test", false)
      assert [request] = Scripted.requests(denied)
      refute request.system =~ "Prior scoped experience"
    else
      assert Enum.any?(prepared.harness.notices, &String.contains?(&1, "No OS sandbox"))
    end
  end

  test "a later hook can withhold prepared notes and inspection reports that loss", ctx do
    train(ctx)
    provider = Scripted.new([Scripted.complete("answer")])

    run(
      %{ctx | host: Keyword.put(ctx.host, :extensions, [Withhold])},
      provider,
      "Investigate the next failing test",
      false
    )

    assert [request] = Scripted.requests(provider)
    refute request.system =~ "Prior scoped experience"
    assert {:ok, info} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    assert info["last"]["action"] == "task_local_context"
    assert info["delivery"]["outcome"] == "withheld"
    assert info["delivery"]["added_bytes"] == 0
    assert inspect_command(ctx).message =~ "recall withheld"
  end

  test "learning commands preserve opt-out through erasure and refuse invalid arguments", ctx do
    state = %{home: ctx.options.host.state_dir, enabled: true}
    context = %{cwd: ctx.cwd}
    assert inspect_command(ctx).message =~ "awaiting experience"
    assert %{state: :error, message: reason} = Loop.command(state, "undo", "", context)
    assert reason =~ "refused"
    assert %{state: :error} = Loop.command(state, "off", "another-project", context)
    assert inspect_command(ctx).badge == "learning"
    assert %{badge: "learning off"} = Loop.command(state, "off", "", context)
    assert %{badge: "learning off"} = Loop.command(state, "forget", "", context)
    assert {:ok, info} = Loop.inspect(state.home, ctx.cwd)
    refute info["enabled"]
    File.write!(Path.join(info["evidence_directory"], "control.json"), "invalid")
    assert %{state: :unavailable, message: message} = inspect_command(ctx)
    assert message =~ "original task retained"
  end

  test "inspect distinguishes pending, prepared and inconclusive evidence from delivery", ctx do
    alias Lemieux.CLI.Learning.Journal
    home = ctx.options.host.state_dir
    assert {:ok, info} = Loop.inspect(home, ctx.cwd)
    root = info["evidence_directory"]

    for {action, expected} <- [
          {"refinement_intent", "verification pending"},
          {"task_local_context", "recall prepared"},
          {"task_local_refinement", "task-local refinement"},
          {"abstained", "refinement inconclusive"}
        ] do
      assert :ok =
               Journal.update(root, fn control ->
                 {:ok, Map.put(control, "last", %{"action" => action, "learning_requests" => 2})}
               end)

      status = inspect_command(ctx)
      assert status.message =~ expected
      refute status.message =~ "delivered"
    end
  end

  defp inspect_command(ctx) do
    state = %{home: ctx.options.host.state_dir, enabled: true}
    Loop.command(state, "inspect", "", %{cwd: ctx.cwd})
  end

  test "undo restores the exact request base and keeps exposure audit", ctx do
    train(ctx)
    recalled = Scripted.new([Scripted.complete("looked at the recovery")])
    run(ctx, recalled, "Investigate the next failing test", false)
    assert [with_experience] = Scripted.requests(recalled)
    base = with_experience.system |> String.split("\n\nPrior scoped experience") |> hd()
    assert {:ok, before_undo} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)

    for n <- 1..1000 do
      File.write!(
        Path.join([before_undo["evidence_directory"], "evidence", "quota-#{n}.json"]),
        ""
      )
    end

    assert :ok = Loop.undo(ctx.options.host.state_dir, ctx.cwd)
    assert {:ok, info} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    assert info["last"]["restored_system_sha256"] == Lemieux.Contract.sha256(base)
    assert [_ | _] = info["blocked"]
    evidence = File.ls!(Path.join(info["evidence_directory"], "evidence"))

    ordinary = Scripted.new([Scripted.complete("ordinary")])
    run(ctx, ordinary, "Investigate the next failing test", false)
    assert [request] = Scripted.requests(ordinary)
    assert request.system == base

    assert Enum.all?(
             evidence,
             &File.exists?(Path.join([info["evidence_directory"], "evidence", &1]))
           )
  end

  test "one interactive session consumes earlier task experience and obeys an immediate opt-out",
       ctx do
    provider =
      training_steps() ++
        [
          Scripted.complete("second"),
          Scripted.complete("Test recovery"),
          Scripted.complete("third")
        ]

    provider = Scripted.new(provider)
    host = Keyword.merge(ctx.host, provider: provider, interactive?: true, max_requests: 8)
    assert {:ok, session} = Runtime.start_session(ctx.options, host)

    for prompt <- ["Fix the failing test", "Investigate the next failing test"] do
      await_prompt(session, prompt)
    end

    assert Enum.at(Scripted.requests(provider), 5).system =~ "Prior scoped experience"
    assert :ok = Loop.set_enabled(ctx.options.host.state_dir, ctx.cwd, false)
    await_prompt(session, "Investigate a third failing test")
    refute List.last(Scripted.requests(provider)).system =~ "Prior scoped experience"
    GenServer.stop(session)
    assert length(Scripted.requests(provider)) == 8
  end

  test "malformed or symlinked policy and busy storage preserve the original task", ctx do
    File.mkdir_p!(Path.join(ctx.cwd, ".lmx"))
    File.write!(Path.join(ctx.cwd, ".lmx/learning.json"), "{bad")
    run(ctx, Scripted.new([Scripted.complete("ordinary")]), "test", false)
    refute File.exists?(Path.join(ctx.options.host.state_dir, "learning"))

    File.rm!(Path.join(ctx.cwd, ".lmx/learning.json"))
    assert :ok = Loop.set_enabled(ctx.options.host.state_dir, ctx.cwd, true)
    assert {:ok, info} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    File.mkdir!(Path.join(info["evidence_directory"], "control.lock"))
    provider = Scripted.new([Scripted.complete("original retained")])
    run(ctx, provider, "test", false)
    assert [request] = Scripted.requests(provider)
    refute request.system =~ "Prior scoped experience"
    File.rmdir!(Path.join(info["evidence_directory"], "control.lock"))
    File.rm!(Path.join(info["evidence_directory"], "control.json"))
    File.ln_s!(Path.join(ctx.cwd, "value"), Path.join(info["evidence_directory"], "control.json"))
    assert {:error, :unsafe_learning_path} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    provider = Scripted.new([Scripted.complete("still ordinary")])
    run(ctx, provider, "test", false)
    assert length(Scripted.requests(provider)) == 1
    assert File.read!(Path.join(ctx.cwd, "value")) == "broken"
  end

  test "undo blocks derived observations from reintroducing the same experience", ctx do
    train(ctx)
    File.write!(Path.join(ctx.cwd, "value"), "broken")
    train(ctx)
    assert {:ok, before_undo} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    assert before_undo["retained"] >= 2
    assert length(before_undo["last"]["lesson_ids"]) == 1
    assert :ok = Loop.undo(ctx.options.host.state_dir, ctx.cwd)
    assert {:ok, undone} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    assert length(undone["blocked"]) == before_undo["retained"]
    provider = Scripted.new([Scripted.complete("original behavior")])
    run(ctx, provider, "Investigate the next failing test", false)
    assert [request] = Scripted.requests(provider)
    refute request.system =~ "Prior scoped experience"
  end

  test "personal opt-out and changed model refuse reuse", ctx do
    train(ctx)
    opts = ctx.options

    for options <- [
          %{opts | model: "test:changed"},
          put_in(opts.config.settings["learning"], false)
        ] do
      provider = Scripted.new([Scripted.complete("ordinary")])
      run(%{ctx | options: options}, provider, "Investigate the next failing test", false)
      assert [request] = Scripted.requests(provider)
      refute request.system =~ "Prior scoped experience"
    end
  end

  defp train(ctx), do: run(ctx, Scripted.new(training_steps()), "Fix the failing test", false)

  defp training_steps,
    do: [
      Scripted.tool_call("fail", "bash", %{"command" => "make test"}),
      Scripted.tool_call("read", "read", %{"path" => "value"}),
      Scripted.tool_call("fix", "write", %{"path" => "value", "content" => "fixed"}),
      Scripted.tool_call("pass", "bash", %{"command" => "make test"}),
      Scripted.complete("fixed")
    ]

  test "opt-out persists and takes effect for an already assembled session", ctx do
    assert :ok = Loop.set_enabled(ctx.options.host.state_dir, ctx.cwd, false)

    provider =
      Scripted.new([
        fn request ->
          refute request.system =~ "Prior scoped experience"
          Scripted.complete("ordinary result")
        end
      ])

    run(ctx, provider, "Investigate the failing test", false)
    assert {:ok, status} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    refute status["enabled"]
    assert status["retained"] == 0
    assert length(Scripted.requests(provider)) == 1
  end

  test "forget removes recalled content and captures but preserves opt-out, history and accounting",
       ctx do
    train(ctx)
    home = ctx.options.host.state_dir
    assert {:ok, before_forget} = Loop.inspect(home, ctx.cwd)
    assert is_integer(before_forget["retained"]) and before_forget["retained"] > 0
    root = before_forget["evidence_directory"]

    audit =
      Paths.write(
        root,
        "refinement/held/usage.json",
        ~s({"state":"unknown","allocated_slots":48})
      )

    transcripts = Path.join(ctx.tmp_dir, "sessions")
    history = Map.new(Path.wildcard(Path.join(transcripts, "*.jsonl")), &{&1, File.read!(&1)})
    assert map_size(history) > 0
    assert :ok = Loop.set_enabled(home, ctx.cwd, false)

    assert :ok = Loop.forget(home, ctx.cwd)
    assert {:ok, forgotten} = Loop.inspect(home, ctx.cwd)
    refute forgotten["enabled"]
    assert forgotten["retained"] == 0
    assert forgotten["last"]["action"] == "forget"
    assert {:ok, []} = Capture.history(Path.join(home, "capture"), ctx.cwd)
    assert File.read!(audit) == ~s({"state":"unknown","allocated_slots":48})
    assert Enum.all?(history, fn {path, bytes} -> File.read!(path) == bytes end)

    assert Enum.all?(Path.wildcard(Path.join(root, "lessons/*.json")), fn path ->
             String.ends_with?(path, ".pruned.json")
           end)

    assert :ok = Loop.set_enabled(home, ctx.cwd, true)
    provider = Scripted.new([Scripted.complete("fresh context")])
    run(ctx, provider, "Investigate the next failing test", false)
    assert [request] = Scripted.requests(provider)
    refute request.system =~ "Prior scoped experience"
    assert :ok = Loop.forget(home, ctx.cwd)
  end

  test "forget leaves an interrupted session's consumed allocation and unknown state unchanged",
       ctx do
    home = ctx.options.host.state_dir
    provider = Scripted.new([])

    {:ok, session} =
      Runtime.start_session(ctx.options, Keyword.merge(ctx.host, provider: provider))

    intent = %{"complete" => false, "slots" => 48, "prompts" => [], "pending" => "interrupted"}
    assert {:ok, document} = Session.put_document(session, "lmx.learning.refinement", 0, intent)
    assert :ok = Loop.forget(home, ctx.cwd)
    assert {:ok, ^document} = Session.document(session, "lmx.learning.refinement")
    assert Scripted.requests(provider) == []
    GenServer.stop(session)
  end

  test "forget refuses an active workspace writer and a symlinked lesson directory", ctx do
    train(ctx)
    home = ctx.options.host.state_dir
    assert {:ok, info} = Loop.inspect(home, ctx.cwd)
    root = info["evidence_directory"]
    assert {:ok, claim} = JSONL.lock(%{dir: root}, "operation")

    try do
      assert {:error, _busy} = Loop.forget(home, ctx.cwd)
      assert {:ok, unchanged} = Loop.inspect(home, ctx.cwd)
      assert unchanged["retained"] == info["retained"]
    after
      JSONL.unlock(%{dir: root}, "operation", claim)
    end

    File.rename!(Path.join(root, "lessons"), Path.join(root, "saved-lessons"))
    File.ln_s!(Path.join(root, "saved-lessons"), Path.join(root, "lessons"))
    assert {:error, _unsafe} = Loop.forget(home, ctx.cwd)

    assert {:ok, records} =
             Capture.history(Path.join(home, "capture"), ctx.cwd)

    assert records != []
  end

  test "full history is actionable and forgetting cannot reset its audit quota", ctx do
    home = ctx.options.host.state_dir
    assert :ok = Loop.set_enabled(home, ctx.cwd, false)
    assert {:ok, info} = Loop.inspect(home, ctx.cwd)
    evidence = Paths.directory!(info["evidence_directory"], "evidence")
    for n <- 1..1000, do: File.write!(Path.join(evidence, "quota-#{n}.json"), "")

    assert {:ok, full} = Loop.inspect(home, ctx.cwd)
    assert full["history_full"]
    assert full["history_records"] == full["history_limit"]
    assert full["retention_help"] =~ "archive"
    assert :ok = Loop.forget(home, ctx.cwd)
    assert {:ok, after_forget} = Loop.inspect(home, ctx.cwd)
    assert after_forget["history_full"]
    assert length(File.ls!(evidence)) == 1000
  end

  test "an equal-budget recall-only host can decline active replay without losing delivery",
       ctx do
    train(ctx)
    File.write!(Path.join(ctx.cwd, "value"), "broken")
    usage = [usage: %{"input_tokens" => 2, "output_tokens" => 2}]

    provider =
      Scripted.new([
        Scripted.tool_call("check", "bash", %{"command" => "make test"}, usage),
        Scripted.complete("observed", usage)
      ])

    host =
      Keyword.merge(ctx.host,
        provider: provider,
        job_limits: [max_requests: 192],
        max_requests: 8,
        learning_replay: false
      )

    assert {:ok, session} = Runtime.start_session(ctx.options, host)
    await_prompt(session, "Investigate the next failing test")
    [first, _] = Scripted.requests(provider)
    assert first.system =~ "Prior scoped experience"
    assert Session.budget(session).job.requests == 2
    GenServer.stop(session)
    assert {:ok, info} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    assert info["last"]["reason"] == "host_replay_disabled"
    assert info["delivery"]["outcome"] == "delivered"
    assert info["learning_requests"] == 0
    assert inspect_command(ctx).message =~ "refinement skipped"

    # A later decision to skip probing must not erase the original
    # application. In particular, the new failure is derived from it.
    base = first.system |> String.split("\n\nPrior scoped experience") |> hd()
    assert :ok = Loop.undo(ctx.options.host.state_dir, ctx.cwd)
    assert {:ok, after_undo} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    assert after_undo["last"]["restored_system_sha256"] == Lemieux.Contract.sha256(base)
    assert length(after_undo["blocked"]) == info["retained"]
    assert is_nil(after_undo["delivery"])
    assert {:error, :no_task_local_adaptation} = Loop.undo(ctx.options.host.state_dir, ctx.cwd)
  end

  test "small, dollar-limited and unmeasured jobs abstain without extra requests", ctx do
    for {limits, measured?, reason} <- [
          {[max_requests: 124], true, "insufficient_frozen_experiment_allowance"},
          {[max_requests: 192, max_cost_usd: 1.0], true, "finite_unpriced_job_required"},
          {[max_requests: 192], false, "parent_usage_unknown"}
        ] do
      usage =
        if measured?,
          do: [usage: %{"input_tokens" => 2, "output_tokens" => 2, "cost_usd" => 0.001}],
          else: []

      provider =
        Scripted.new(
          [
            Scripted.tool_call("fail", "bash", %{"command" => "make test"}, usage),
            Scripted.complete("observed", usage)
          ],
          estimated_cost_usd: 0.001
        )

      {:ok, session} =
        Runtime.start_session(
          ctx.options,
          Keyword.merge(ctx.host, provider: provider, job_limits: limits, max_requests: 8)
        )

      assert {:ok, _} = Session.await(session, "Investigate the failing test", timeout: :infinity)
      assert length(Scripted.requests(provider)) == 2
      assert {:ok, info} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
      assert info["last"]["reason"] == reason
      assert info["learning_requests"] == 0
      assert inspect_command(ctx).message =~ "refinement skipped"
      refute inspect_command(ctx).message =~ "abstained · recall abstained"
      assert Session.budget(session).job.requests == 2
      GenServer.stop(session)
    end
  end

  test "an interrupted learning intent survives resume and cannot authorize a retry", ctx do
    provider =
      Scripted.new([
        Scripted.tool_call("fail", "bash", %{"command" => "make test"},
          usage: %{"input_tokens" => 2, "output_tokens" => 2}
        ),
        Scripted.complete("observed", usage: %{"input_tokens" => 2, "output_tokens" => 2})
      ])

    host = Keyword.merge(ctx.host, provider: provider, job_limits: [max_requests: 192])
    {:ok, session} = Runtime.start_session(ctx.options, host)
    id = Session.id(session)

    assert {:ok, _} =
             Session.put_document(session, "lmx.learning.refinement", 0, %{
               "complete" => false,
               "slots" => 28,
               "prompts" => [],
               "pending" => "interrupted"
             })

    GenServer.stop(session)

    {:ok, resumed} = Runtime.start_session(Runtime.resume_options(ctx.options, id), host)
    assert {:ok, _} = Session.await(resumed, "Investigate the failing test", timeout: :infinity)
    assert length(Scripted.requests(provider)) == 2
    assert {:ok, info} = Loop.inspect(ctx.options.host.state_dir, ctx.cwd)
    assert info["last"]["reason"] == "learning_requires_recovery"

    assert {:ok, %{value: %{"complete" => false}}} =
             Session.document(resumed, "lmx.learning.refinement")

    GenServer.stop(resumed)
  end

  defp run(ctx, provider, prompt, interactive) do
    host = Keyword.merge(ctx.host, provider: provider, interactive?: interactive, max_requests: 5)
    assert {:ok, session} = Runtime.start_session(ctx.options, host)
    await_prompt(session, prompt)
    GenServer.stop(session)
  end

  defp await_prompt(session, prompt) do
    id = Session.id(session)

    # One training prompt contains five tool/model turns and their capture
    # hooks. CI can legitimately take longer than one event's five-second
    # window for all of that. Await the bounded prompt's completion first;
    # the subscriber must still receive its terminal event at the default wait.
    assert {:ok, _result} = Session.await(session, prompt)
    assert_receive {:lemieux, ^id, {:finished, _reason}}
  end
end
