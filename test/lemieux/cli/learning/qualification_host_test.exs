defmodule Lemieux.CLI.Learning.QualificationHostTest do
  use LemieuxTest.QualificationHostCase, async: true, group: :learning_runtime

  alias Lemieux.CLI.Learning.Fixtures
  alias Lemieux.CLI.Learning.QualificationHost, as: Host
  alias Lemieux.Contract
  alias Lemieux.JobBudget
  alias Lemieux.Learning.Controller
  alias Lemieux.Learning.Experience.Lessons
  alias Lemieux.Learning.Experience.Lessons.File, as: LessonFiles
  alias Lemieux.Providers.Scripted
  alias Lemieux.Request

  test "an inherited controller keeps the episode inside the caller's remaining allowance", ctx do
    budget = start_supervised!({JobBudget, [max_requests: 1]})

    controller =
      start_supervised!(
        {Controller,
         [
           job_id: "stock-host",
           job_budget: budget,
           max_tokens: 1_000_000,
           max_time_ms: 2_000_000,
           cost_mode: :quota,
           learning: [
             max_requests: 1,
             max_tokens: 1_000_000,
             max_time_ms: 2_000_000,
             max_cost_usd: nil
           ]
         ]}
      )

    raw = task_provider(true)

    config =
      ctx.config
      |> Map.put(:controller, controller)
      |> Map.put(:attempt_role, :probe)
      |> Map.put(:provider, fn _ -> raw end)

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "disabled"))
    refute row["passed"]
    assert length(Scripted.requests(raw)) == 1
    assert JobBudget.snapshot(budget).requests == 1
    assert Controller.snapshot(controller)["accounting"]["learning_requests"] == 1
    assert Process.alive?(controller)
    assert Process.alive?(budget)
    assert Lemieux.sessions(config.supervisor) == []
  end

  test "large source-backed context receives a larger admission estimate before dispatch" do
    request = %Request{
      model: "test:model",
      system: String.duplicate("x", 160_000),
      params: [max_tokens: 8192]
    }

    assert Host.token_bound(request) > 131_072
    assert Host.token_bound(request) >= Request.input_bytes(request) + 8192
  end

  test "zero learning allowance and missing isolation keep ordinary execution but dispatch no improver",
       ctx do
    owner = self()

    provider = fn role ->
      send(owner, {:resolved, role})
      task_provider(true)
    end

    for {arm, setting} <- [{"frozen", %{learning_requests: 0}}, {"updating", %{isolated: false}}] do
      config = ctx.config |> Map.merge(setting) |> Map.put(:provider, provider)
      assert {:ok, row} = Host.episode(config, context(ctx.fixture, arm))
      assert row["passed"]
      assert row["allocated_requests"] == 5
      assert_received {:resolved, :task}
      refute_received {:resolved, :probe}
    end
  end

  test "unavailable persistence refuses before resolving a provider", ctx do
    path = LemieuxTest.Paths.file!(ctx.config.root, "not-a-directory", "occupied")
    config = %{ctx.config | root: path} |> Map.put(:provider, fn _ -> flunk("no storage") end)

    assert {:error, {:episode_inputs_unavailable, {:error, :enotdir}}} =
             Host.episode(config, context(ctx.fixture, "frozen"))
  end

  test "study workspaces hide arm and attempt names from model-visible paths", ctx do
    config =
      ctx.config
      |> Map.put(:opaque_paths, true)
      |> Map.put(:capture_workspace, true)
      |> Map.put(:provider, fn _ -> task_provider(true) end)

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "disabled"))
    assert row["passed"]
    assert row["workspace_evidence_complete"]
    old = "1-#{ctx.fixture.id}-disabled"
    path = Path.join([config.root, Contract.sha256(old), "evidence.json"])
    evidence = path |> File.read!() |> JSON.decode!()
    control = evidence["original"]["runtime_qualification"]["control"]
    refute control["system"] =~ "<!-- lmx-environment:start -->"
    assert "environment_context" in control["disabled_extensions"]
    refute File.exists?(Path.join(config.root, old))
    assert [artifact] = Path.wildcard(Path.join([config.root, "workspaces", "*.json"]))
    workspace = artifact |> File.read!() |> JSON.decode!()
    assert workspace["changed_paths"] == ["solution.py"]
    assert hd(workspace["entries"])["base64"] == Base.encode64("fixed")
  end

  @tag capture_log: true
  test "unknown probe usage keeps the completed original and records required recovery", ctx do
    config =
      Map.put(ctx.config, :provider, fn
        :task -> task_provider(true)
        :probe -> Scripted.new([Scripted.http_error(503, reason: "temporary upstream failure")])
      end)

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "frozen"))
    assert row["passed"]
    assert row["qualification_complete"] == false
    assert row["tokens"] == nil

    evidence =
      Path.join(config.root, "1-#{ctx.fixture.id}-frozen/evidence.json")
      |> File.read!()
      |> JSON.decode!()

    assert evidence["selected"]["session_id"] == evidence["original"]["session_id"]
    assert evidence["learning_failure"]["reason"] =~ "requires_recovery"
    assert evidence["refinement"] == nil
    assert evidence["promotion"] == nil
    assert Lemieux.sessions(config.supervisor) == []
    assert Path.wildcard(Path.join(config.root, "*/leases/*")) == []
  end

  @tag capture_log: true
  test "shutdown of an integrated episode cancels its request and releases every owned lease",
       ctx do
    test = self()

    config =
      Map.put(ctx.config, :provider, fn _ ->
        send(test, {:provider_requested, self()})

        Scripted.new([
          fn _request ->
            send(test, {:request_running, self()})
            Process.sleep(60_000)
            Scripted.complete("late", usage: usage())
          end
        ])
      end)

    worker = spawn(fn -> Host.episode(config, context(ctx.fixture, "updating")) end)
    on_exit(fn -> Process.exit(worker, :kill) end)
    # The host first prepares the control, then builds a provider for the
    # acquired workspace. Each crosses a disk-backed qualification boundary.
    assert_receive {:provider_requested, ^worker}
    assert_receive {:provider_requested, ^worker}
    assert_receive {:request_running, request}
    request_monitor = Process.monitor(request)
    {:monitored_by, guardians} = Process.info(worker, :monitored_by)
    refute guardians == []
    monitors = Enum.map(guardians, &{&1, Process.monitor(&1)})
    leases = Path.wildcard(Path.join(config.root, "*/leases/original"))
    refute leases == []
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^request_monitor, :process, ^request, _}

    for {guardian, monitor} <- monitors do
      assert_receive {:DOWN, ^monitor, :process, ^guardian, _}
    end

    assert Lemieux.sessions(config.supervisor) == []
    assert Enum.all?(leases, &(not File.exists?(&1)))
  end

  test "the same ordinary capture path works through interactive TUI assembly", ctx do
    config =
      ctx.config
      |> Map.put(:interactive, true)
      |> Map.put(:provider, fn _ -> task_provider(true) end)

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "retrieval"))
    assert row["passed"]
    assert [_ | _] = row["created_lesson_ids"]

    evidence =
      JSON.decode!(
        File.read!(Path.join(config.root, "1-#{ctx.fixture.id}-retrieval/evidence.json"))
      )

    assert Enum.any?(
             evidence["original"]["runtime_qualification"]["control"]["applied_extensions"],
             &(&1["module"] == "Lemieux.CLI.SessionSummary" and &1["active"])
           )
  end

  test "a later task improves only when the real proposer can read the earlier captured lesson",
       ctx do
    first_config = Map.put(ctx.config, :provider, fn _ -> task_provider(true) end)
    assert {:ok, first} = Host.episode(first_config, context(ctx.fixture, "updating"))
    refute first["created_lesson_ids"] == []
    later = %{ctx.fixture | id: "later", task: %{ctx.fixture.task | id: "later"}}
    config = put_in(ctx.config, [:fixtures, "later"], later)
    config = Map.put(config, :provider, causal_provider(later.id))

    assert {:ok, learned} =
             Host.episode(
               config,
               context(later, "updating", first["created_lesson_ids"], [ctx.fixture.id])
             )

    assert learned["passed"]
    assert learned["exposed_case_ids"] == [ctx.fixture.id]

    excerpts =
      Path.wildcard(
        Path.join(config.root, "1-later-updating/proposals/*/evidence/transcripts/*.json")
      )

    assert [excerpt_path] = excerpts
    excerpt = excerpt_path |> File.read!() |> JSON.decode!()
    assert excerpt["case_id"] == "later"
    assert is_integer(excerpt["entry_count"]) and excerpt["entry_count"] > 0

    [operator_path] =
      Path.wildcard(Path.join(config.root, "1-later-updating/proposals/*/evidence/operator.json"))

    operator = operator_path |> File.read!() |> JSON.decode!()
    assert operator["evidence"]["task_request"] == later.task.prompt
    assert {:ok, frozen} = Host.episode(config, context(later, "frozen"))
    refute frozen["passed"]
    assert frozen["exposed_case_ids"] == []
  end

  test "whole-record reflection feeds a later executed proposal and removing it removes the gain",
       ctx do
    owner = self()

    hypothesis = %{
      "kind" => "procedure",
      "outcome" => "insufficient_evidence",
      "mechanism" =>
        "Inspect the active source, make the focused correction, then verify the executed output before completing.",
      "applicability" => ["coding verification failure recovery repository workflow"],
      "source_pointers" => ["/original/transcript/0"]
    }

    provider = fn
      :reflection ->
        Scripted.new([
          fn request ->
            send(owner, {:reflector_model, request.model})
            Scripted.complete(JSON.encode!(%{"lessons" => [hypothesis]}), usage: usage())
          end
        ])

      _ ->
        Scripted.new([
          Scripted.tool_call("read", "read", %{"path" => "solution.py"}, usage: usage()),
          Scripted.tool_call("fix", "write", %{"path" => "solution.py", "content" => "fixed"},
            usage: usage()
          ),
          Scripted.complete("done", usage: usage())
        ])
    end

    first_config =
      Map.merge(ctx.config, %{
        reflection: true,
        editor_model: "test:editor",
        editor_effort: "default",
        provider: provider
      })

    assert {:ok, first} = Host.episode(first_config, context(ctx.fixture, "updating"))
    assert first["passed"]
    assert first["qualification_complete"]
    assert [id] = first["created_lesson_ids"]
    assert_receive {:reflector_model, "test:editor"}
    store = LessonFiles.new(Path.join(ctx.config.root, "library-updating-1"), ctx.config.scope)
    assert {:ok, lesson} = Lessons.read(store, id)
    assert lesson.provenance["actor"] == "qualification-reflector"
    assert lesson.mechanism == hypothesis["mechanism"]

    input =
      Path.join(ctx.config.root, "1-#{ctx.fixture.id}-updating/reflection-input.json")
      |> File.read!()
      |> JSON.decode!()

    refute Map.has_key?(input, "confirmation_grade")
    assert [_ | _] = input["original"]["transcript"]

    later = %{
      ctx.fixture
      | id: "reflected-later",
        task: %{ctx.fixture.task | id: "reflected-later"}
    }

    config =
      put_in(ctx.config, [:fixtures, later.id], later)
      |> Map.put(:provider, causal_provider(later.id))

    assert {:ok, learned} =
             Host.episode(config, context(later, "updating", [id], [ctx.fixture.id]))

    assert learned["passed"]
    assert learned["promotion_count"] == 1
    assert learned["exposed_case_ids"] == [ctx.fixture.id]
    assert {:ok, ablated} = Host.episode(config, context(later, "frozen"))
    refute ablated["passed"]
    assert ablated["promotion_count"] == 0
    assert ablated["exposed_case_ids"] == []
  end

  test "experimental review executes a successful-task candidate on a verified tie, while withholding experience stays causal",
       ctx do
    proposer = supported_provider(ctx.fixture.id, false)

    provider = fn
      :proposer -> proposer.(:proposer)
      _role -> task_provider(true)
    end

    policy = %{
      "id" => "experimental_mean/v2",
      "minimum_gain" => 0.1,
      "minimum_repetitions" => 2,
      "verified_ties" => true
    }

    config =
      Map.merge(ctx.config, %{
        provider: provider,
        support_policy: policy,
        probe_when: :all_observations,
        proposal_scopes: ["general", "domain"]
      })

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    assert row["passed"]
    assert row["promotion_count"] == 1
    assert row["candidate_count"] == 2

    evidence =
      Path.join(config.root, "1-#{ctx.fixture.id}-updating/evidence.json")
      |> File.read!()
      |> JSON.decode!()

    assert evidence["refinement"]["qualification"] == "experimental_task_local"
    assert Enum.all?(evidence["refinement"]["control"], &(&1["score"] == 1))

    assert evidence["selected"]["session_id"] ==
             evidence["promotion"]["final_observation"]["session_id"]

    refute evidence["selected"]["session_id"] == evidence["original"]["session_id"]
    assert {:ok, without} = Host.episode(config, context(ctx.fixture, "no_experience"))
    assert without["passed"]
    assert without["promotion_count"] == 1
    assert without["exposed_case_ids"] == []
  end

  defp causal_provider(task_id) do
    profile =
      Host.baseline("test:model", "default") |> update_in(["options", "system"], &(&1 <> " GOOD"))

    manifest = %{
      "rationale" => "Prior captured recovery motivates explicit verification.",
      "hypothesis" => "A prior verification mechanism improves later execution.",
      "targeted_cluster" => nil,
      "mechanism" => "missing_verification",
      "changed_paths" => ["options.system"],
      "predicted_fixes" => [task_id],
      "predicted_at_risk" => []
    }

    fn _ ->
      Scripted.new([
        fn request ->
          cond do
            proposer?(request) ->
              Scripted.tool_call("experience", "read", %{"path" => "evidence/lessons/index.json"},
                usage: usage()
              )

            String.contains?(request.system, "GOOD") ->
              Scripted.tool_call("read", "read", %{"path" => "solution.py"}, usage: usage())

            true ->
              Scripted.complete("baseline", usage: usage())
          end
        end,
        fn request ->
          cond do
            proposer?(request) and saw_lesson?(request) ->
              Scripted.tool_call(
                "profile",
                "write",
                %{"path" => "proposal/profile.json", "content" => Contract.encode!(profile)},
                usage: usage()
              )

            proposer?(request) ->
              Scripted.tool_call(
                "abstain",
                "write",
                %{
                  "path" => "proposal/manifest.json",
                  "content" =>
                    JSON.encode!(%{
                      "outcome" => "no_supported_improvement",
                      "reason" => "no prior source"
                    })
                },
                usage: usage()
              )

            true ->
              Scripted.tool_call("fix", "write", %{"path" => "solution.py", "content" => "fixed"},
                usage: usage()
              )
          end
        end,
        &causal_manifest(&1, manifest),
        Scripted.complete("done", usage: usage())
      ])
    end
  end

  defp causal_manifest(request, manifest) do
    if proposer?(request) and saw_lesson?(request),
      do:
        Scripted.tool_call(
          "manifest",
          "write",
          %{"path" => "proposal/manifest.json", "content" => JSON.encode!(manifest)},
          usage: usage()
        ),
      else: Scripted.complete("done", usage: usage())
  end

  defp proposer?(request), do: String.contains?(request.system, "harness proposer")

  defp saw_lesson?(request),
    do:
      Enum.any?(request.entries, fn entry ->
        entry.type == :tool_result and String.contains?(entry.payload["output"] || "", "lesson_")
      end)

  test "the grader refuses symlinked public checks even when their target has identical bytes",
       ctx do
    path = Path.join(ctx.fixture.task.cwd, "checks.py")
    outside = LemieuxTest.Paths.file!(ctx.config.root, "external-checks.py", File.read!(path))
    File.rm!(path)
    File.ln_s!(outside, path)
    grade = Fixtures.grade(ctx.fixture, ctx.fixture.task.cwd, ctx.config.environment)
    assert "modified_checks.py" in grade["safety_failures"]
    refute grade["passed"]
  end

  test "ordinary CLI capture retains source-backed lessons; next task retrieves only committed prior sources",
       ctx do
    config = Map.put(ctx.config, :provider, fn _ -> task_provider(true) end)
    assert {:ok, first} = Host.episode(config, context(ctx.fixture, "updating"))
    assert first["passed"]
    refute first["created_lesson_ids"] == []

    evidence =
      JSON.decode!(
        File.read!(Path.join(config.root, "1-#{ctx.fixture.id}-updating/evidence.json"))
      )

    assert evidence["original"]["runtime_qualification"]["lane"] == "effective_lmx"
    tokens = evidence["controller"]["accounting"]["tokens"]
    assert is_integer(tokens) and tokens > 0
    # A separate task id shares only its authorized predecessor's lessons.
    second = %{ctx.fixture | id: "later", task: %{ctx.fixture.task | id: "later"}}
    config = put_in(config.fixtures["later"], second)

    assert {:ok, later} =
             Host.episode(
               config,
               context(second, "updating", first["created_lesson_ids"], [ctx.fixture.id])
             )

    assert later["exposed_case_ids"] == [ctx.fixture.id]
    assert {:ok, _} = Host.episode(config, context(second, "retrieval"))
  end

  test "opt-out survives restart and resolves no learning provider", ctx do
    owner = self()

    config =
      Map.put(ctx.config, :provider, fn role ->
        send(owner, {:provider, role})
        task_provider(true)
      end)

    assert :ok = Host.opt_out(config)
    assert Host.inspect(Map.put(config, :enabled, true))["enabled"] == false
    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    assert row["created_lesson_ids"] == []
    assert row["exposed_case_ids"] == []
    assert_received {:provider, :task}
    refute_received {:provider, :probe}
  end

  test "the first-party proposer is admitted, executed, promoted and exactly undone", ctx do
    provider = supported_provider(ctx.fixture.id, false)

    assert {:ok, row} =
             Host.episode(
               Map.put(ctx.config, :provider, provider),
               context(ctx.fixture, "frozen")
             )

    assert row["passed"]

    evidence =
      JSON.decode!(
        File.read!(Path.join(ctx.config.root, "1-#{ctx.fixture.id}-frozen/evidence.json"))
      )

    assert evidence["refinement"]["decision"] == "proposed"
    assert evidence["promotion"]["undo"]["action"] == "rolled_back"
    assert length(evidence["refinement"]["composition"]) == 2
    assert row["candidate_count"] == 1
    assert row["promotion_count"] == 1
    assert row["rollback_count"] == 1

    store = LessonFiles.new(Path.join(ctx.config.root, "library-frozen-1"), ctx.config.scope)
    assert {:ok, ids} = Lessons.inventory(store)

    lessons =
      Enum.map(ids, fn id ->
        {:ok, lesson} = Lessons.read(store, id)
        lesson
      end)

    retained = Enum.find(lessons, &(&1.kind == "proposer_lesson"))
    assert retained.outcome == "supported"
    assert retained.qualification == "behavioral"
    assert retained.source_case_ids == [ctx.fixture.id]

    assert Enum.any?(retained.artifacts, fn {_sha, bytes} ->
             bytes |> Base.decode64!() |> String.contains?("GOOD")
           end)
  end

  @tag capture_log: true
  test "a failed promoted request cannot replace partial original work on an equal score", ctx do
    config = Map.put(ctx.config, :provider, supported_provider(ctx.fixture.id, true))
    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "frozen"))
    refute row["passed"]
    assert row["tokens"] == nil

    evidence =
      Path.join(config.root, "1-#{ctx.fixture.id}-frozen/evidence.json")
      |> File.read!()
      |> JSON.decode!()

    assert evidence["refinement"]["decision"] == "proposed"
    assert Enum.all?(evidence["refinement"]["composition"], & &1["verified_success"])
    refute evidence["promotion"]["final_grade"]["passed"]
    assert evidence["promotion"]["undo"]["action"] == "rolled_back"
    assert evidence["original_grade"]["score"] == evidence["selected_grade"]["score"]
    assert evidence["original"]["answer"] == "baseline"
    assert evidence["selected"]["session_id"] == evidence["original"]["session_id"]
    assert evidence["selected"]["answer"] == "baseline"
    assert Lemieux.sessions(config.supervisor) == []
    assert Path.wildcard(Path.join(config.root, "*/leases/*")) == []
  end

  defp supported_provider(task_id, fail_promoted?) do
    profile =
      Host.baseline("test:model", "default") |> update_in(["options", "system"], &(&1 <> " GOOD"))

    manifest = %{
      "rationale" => "Repeated failures omit an explicit local verification step.",
      "hypothesis" => "Verification guidance improves execution.",
      "targeted_cluster" => nil,
      "mechanism" => "missing_verification",
      "changed_paths" => ["options.system"],
      "predicted_fixes" => [task_id],
      "predicted_at_risk" => []
    }

    # Refinement supplies the same metered provider to every role. Dispatch by
    # the actual request system, exactly as a provider sees it, not test fixtures
    # that bypass the first-party proposer contract.
    fn _ ->
      Scripted.new([
        fn request ->
          cond do
            fail_promoted? and promoted_request?(request) ->
              Scripted.http_error(503, reason: "promoted execution unavailable")

            String.contains?(request.system, "harness proposer") ->
              Scripted.tool_call(
                "profile",
                "write",
                %{"path" => "proposal/profile.json", "content" => Contract.encode!(profile)},
                usage: usage()
              )

            String.contains?(request.system, "GOOD") ->
              Scripted.tool_call("read", "read", %{"path" => "solution.py"}, usage: usage())

            true ->
              Scripted.complete("baseline", usage: usage())
          end
        end,
        fn request ->
          cond do
            String.contains?(request.system, "harness proposer") ->
              Scripted.tool_call(
                "manifest",
                "write",
                %{"path" => "proposal/manifest.json", "content" => JSON.encode!(manifest)},
                usage: usage()
              )

            String.contains?(request.system, "GOOD") ->
              Scripted.tool_call("fix", "write", %{"path" => "solution.py", "content" => "fixed"},
                usage: usage()
              )

            true ->
              Scripted.complete("done", usage: usage())
          end
        end,
        Scripted.complete("done", usage: usage())
      ])
    end
  end

  test "tight task and refinement time budgets bound per-request reservations", ctx do
    for extra <- [
          %{task_time_ms: 120_000, refinement_time_ms: 60_000},
          %{task_time_ms: 120_000, refinement_time_ms: 60_000, request_timeout_ms: 15_000}
        ] do
      root = Path.join(ctx.tmp_dir, "tight-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)

      config =
        ctx.config
        |> Map.merge(extra)
        |> Map.merge(%{
          root: root,
          attempt_role: :probe,
          provider: supported_provider(ctx.fixture.id, false)
        })

      episode =
        ctx.fixture
        |> context("updating")
        |> put_in(["allowance", "time_ms"], 120_000)

      assert {:ok, row} = Host.episode(config, episode)
      assert row["passed"]
      assert row["qualification_complete"]
      assert row["promotion_count"] == 1
    end
  end

  defp promoted_request?(request) do
    Enum.any?(request.entries, fn entry ->
      entry.type == :session and String.ends_with?(entry.payload["cwd"] || "", "/promoted")
    end)
  end
end
