defmodule Lemieux.Learning.Discovery.CampaignTest do
  use ExUnit.Case, async: true

  alias Lemieux.Benchmark.Manifest
  alias Lemieux.Evidence.ArtifactReference
  alias Lemieux.JobBudget
  alias Lemieux.Learning.Controller
  alias Lemieux.Learning.Discovery.Campaign
  alias Lemieux.Learning.Discovery.Candidate
  alias Lemieux.Learning.Discovery.Frontier
  alias Lemieux.Learning.Discovery.Plan
  alias Lemieux.Learning.Discovery.State
  alias Lemieux.Learning.Proposer
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.DiscoveryConfig
  alias LemieuxTest.DiscoveryProfileFixtures, as: Profiles
  alias LemieuxTest.DiscoveryScript, as: Script

  @moduletag :tmp_dir

  # One three-turn script serves every session; each turn dispatches on the
  # role the request's system prompt reveals and, for candidate sessions, on
  # the case named in the task prompt. The seed profile fails the second
  # case; a profile carrying the proposer's edit passes both.
  defp provider_factory, do: Script.factory(&turn/2)

  defp turn(1, request) do
    case Script.role(request) do
      :critic ->
        Script.accept("supported", usage: usage())

      :evolver ->
        # Distinct markers keep proposals from sharing a document.
        marker = " IMPROVED: verify the second file (#{System.unique_integer([:positive])})"
        Script.edit(seed_profile(), marker, usage: usage())

      :candidate ->
        improved? = String.contains?(request.system || "", "IMPROVED")

        prompt = Script.prompt(request)

        {path, content} =
          cond do
            String.contains?(prompt, "other.txt") and improved? -> {"other.txt", "ok"}
            String.contains?(prompt, "other.txt") -> {"other.txt", "wrong"}
            true -> {"result.txt", "fixed"}
          end

        Scripted.tool_call("c1", "write", %{"path" => path, "content" => content}, usage: usage())
    end
  end

  defp turn(2, request) do
    case Script.role(request) do
      :evolver ->
        Script.manifest(["dev-2"],
          rationale: "The seed never verifies the second file.",
          hypothesis: "Naming the verification step fixes dev-2.",
          mechanism: "no_verification_after_change",
          usage: usage()
        )

      _other ->
        Scripted.complete("done", usage: usage())
    end
  end

  defp turn(3, _request), do: Scripted.complete("Proposed.", usage: usage())

  defp usage, do: %{"input_tokens" => 20, "output_tokens" => 5}

  setup %{tmp_dir: tmp_dir} do
    fixture = LemieuxTest.Paths.directory!(tmp_dir, "fixture")

    File.write!(Path.join(fixture, "README.md"), "fixture\n")

    manifest_path = Path.join(tmp_dir, "manifest.json")

    result = {"result.txt", "fixed", "test \"$(cat result.txt)\" = fixed"}
    other = {"other.txt", "ok", "test \"$(cat other.txt)\" = ok"}
    tasks = [task("dev-1", result), task("dev-2", other), task("val-1", result)]
    File.write!(manifest_path, JSON.encode!(%{"version" => 1, "tasks" => tasks}))

    %{manifest: manifest_path, output: Path.join(tmp_dir, "campaign")}
  end

  defp task(id, {filename, word, check}) do
    %{
      "id" => id,
      "prompt" => "Create #{filename} containing exactly #{word}.",
      "cwd" => "fixture",
      "grader" => %{"command" => ["sh", "-c", check]},
      "metadata" => %{
        "cluster_id" => id,
        "tags" => ["discovery"],
        "safety" => %{"allowed_changed_paths" => [filename]}
      }
    }
  end

  defp config(ctx, overrides) do
    Keyword.merge(
      [
        id: "campaign-test",
        manifest: ctx.manifest,
        seed_profile: seed_profile(),
        evolver_profile: Proposer.profile("test:model", quota: true),
        critic_profile: Proposer.critic_profile("test:model", quota: true),
        development_case_ids: ["dev-1", "dev-2"],
        validation_case_ids: ["val-1"],
        search: %{"seed" => 3, "fidelity_tiers" => [2]},
        budget: DiscoveryConfig.budget(3, 1_000_000),
        provider: provider_factory(),
        output_dir: ctx.output,
        benchmark: [max_concurrency: 1]
      ],
      overrides
    )
  end

  test "a controlled campaign uses one frozen allocation for probes and retains its plan", ctx do
    allocation = %{requests: 4, tokens: 1_000_000, time_ms: 600_000, cost_usd: nil}
    budget = start_supervised!({JobBudget, max_requests: 4})

    controller =
      start_supervised!(
        {Controller,
         job_id: "campaign",
         job_budget: budget,
         max_tokens: 1_000_000,
         max_time_ms: 700_000,
         cost_mode: :quota,
         learning: [
           max_requests: 4,
           max_tokens: 1_000_000,
           max_time_ms: 600_000,
           max_cost_usd: nil
         ]}
      )

    config =
      config(ctx, [])
      |> Keyword.put(:budget, Map.put(config(ctx, [])[:budget], "maximum_candidates", 1))
      |> Keyword.put(:controller, controller)
      |> Keyword.put(:controller_allocation, allocation)
      |> Keyword.put(:token_bound, fn _ -> 1000 end)

    assert {:ok, result} = Campaign.run(config)
    assert [%{mutation_kind: "seed"}] = result.candidates
    assert JobBudget.snapshot(budget).requests == 4

    assert Controller.snapshot(controller)["accounting"]["tokens"] ==
             result.state.budget["tokens"]

    assert {:ok, frozen} = Campaign.read_plan(config[:output_dir])
    assert frozen.sha256 == result.state.plan_sha256
    assert frozen.budget["maximum_tokens"] == allocation.tokens
  end

  test "a scripted campaign searches, persists its archive and reports a frontier", ctx do
    assert {:ok, result} = Campaign.run(config(ctx, []))

    assert result.state.status == :completed
    assert length(result.candidates) == 3
    [seed | rest] = result.candidates
    assert seed.mutation_kind == "seed"
    assert Enum.all?(rest, &(&1.mutation_kind in ["clonal", "reaction_norm", "cross_lineage"]))
    assert Enum.all?(rest, &(&1.interface_validation["status"] == "passed"))
    assert Enum.all?(rest, &(&1.extensions["critic"]["verdict"] == "accept"))
    assert Enum.all?(rest, &(&1.extensions["prediction"]["fixes"] == ["dev-2"]))

    # The seed fails dev-2; every improved candidate passes both, so the seed is dominated.
    members = Enum.map(result.frontier.members, & &1["candidate_id"])
    refute seed.id in members
    assert members != []
    assert result.calibration["status"] == "calibrated"

    # A candidate whose parent is the seed predicted the dev-2 fix correctly; a
    # candidate proposed from an already-improved parent predicted a fix its
    # parent had made, which calibration scores as imprecise on purpose.
    seed_children = Enum.filter(rest, &(hd(&1.parents)["id"] == seed.id))
    assert seed_children != []

    for child <- seed_children do
      assert result.calibration["candidates"][child.id]["fix_precision"] == 1.0
    end

    dir = ctx.output
    assert File.exists?(Path.join(dir, "exposure.json"))
    assert File.exists?(Path.join(dir, "seed/profile.json"))
    assert length(File.ls!(Path.join(dir, "candidates"))) == 3
    assert length(File.ls!(Path.join(dir, "evaluations"))) == length(result.evaluations)
    assert File.exists?(Path.join(dir, "frontier.json"))
    assert {:ok, plan} = Plan.decode(File.read!(Path.join(dir, "plan.json")))
    assert {:ok, state} = State.decode(plan, File.read!(Path.join(dir, "state.json")))
    assert state.status == :completed
    assert plan.proposer == Proposer.identity(Proposer.profile("test:model", quota: true))
    assert Enum.any?(plan.hard_constraints, &(&1["kind"] == "no_solved_regression"))

    # Every candidate's content and every transcript is retained by digest.
    for candidate <- result.candidates do
      assert File.exists?(Path.join([dir, "artifacts", Candidate.content_sha256(candidate)]))
    end

    assert [_ | _] = result.evaluations

    for evaluation <- result.evaluations do
      assert [%{kind: "transcript"} = reference] = evaluation.artifacts
      bytes = File.read!(Path.join([dir, "artifacts", reference.sha256]))
      assert :ok = ArtifactReference.verify_bytes(reference, bytes)
    end

    report = File.read!(Path.join(dir, "report.md"))
    assert report =~ "# Discovery campaign campaign-test"
    assert report =~ "frontier"
  end

  test "the report counts development cases solved on every attempt, not evaluations", ctx do
    config = config(ctx, search: %{"always_case_ids" => ["dev-2"], "always_attempts" => 2})
    assert {:ok, plan, _seed_bytes} = Campaign.plan(config, String.duplicate("a", 64))
    id = "cand_001"

    candidate =
      Profiles.seed_candidate(plan,
        id: id,
        content_id: id <> "-content",
        rationale_id: id <> "-rationale",
        parents: [LemieuxTest.DiscoveryExampleFixtures.seed_parent(plan)]
      )

    # dev-1 is solved; dev-2 passed once and failed once, so it is not.
    evaluations = [
      evaluation(plan, candidate, "dev-1", 1, 1.0),
      evaluation(plan, candidate, "dev-2", 1, 1.0),
      evaluation(plan, candidate, "dev-2", 2, 0.0)
    ]

    {:ok, state} = plan |> State.new() |> State.start()
    {:ok, frontier} = Frontier.compute(plan, [candidate], evaluations)

    report =
      Campaign.report(plan, %{
        state: state,
        candidates: [candidate],
        evaluations: evaluations,
        frontier: frontier,
        artifacts: %{},
        incomplete: [],
        calibration: nil,
        digest: nil,
        selection: nil,
        acceptance: nil
      })

    assert report =~ "| cand_001 | seed | seed |"
    assert report =~ "| 1/2 |"
    refute report =~ "| 2/3 |"
  end

  test "a live provider is refused without allow_live and an occupied directory is refused",
       ctx do
    live = config(ctx, provider: {Script.NotScripted, %{}})
    assert {:error, :live_campaign_requires_allow_live} = Campaign.run(live)

    File.mkdir_p!(ctx.output)
    File.write!(Path.join(ctx.output, "plan.json"), "{}")
    assert {:error, {:output_dir_not_empty, _dir}} = Campaign.run(config(ctx, []))
  end

  test "the plan refuses cases the manifest does not contain and invalid seeds", ctx do
    assert {:error, {:case_not_in_manifest, "ghost"}} =
             Campaign.run(config(ctx, development_case_ids: ["dev-1", "ghost"]))

    assert {:error, :invalid_session_profile} =
             Campaign.run(config(ctx, seed_profile: %{"nope" => true}))
  end

  test "grader references are derived from argv script names only" do
    {:ok, manifest} =
      Manifest.from_map(
        %{
          "version" => 1,
          "tasks" => [
            %{
              "id" => "a",
              "prompt" => "x",
              "cwd" => ".",
              "grader" => %{"command" => ["sh", "check.sh"]}
            },
            %{
              "id" => "b",
              "prompt" => "x",
              "cwd" => ".",
              "grader" => %{"command" => ["sh", "-c", "test -f result.txt"]}
            },
            %{
              "id" => "c",
              "prompt" => "x",
              "cwd" => ".",
              "grader" => %{"command" => ["elixir", "scripts/check.exs"]}
            }
          ]
        },
        File.cwd!()
      )

    assert Campaign.grader_references(manifest) == ["check.exs", "check.sh"]
  end

  defp evaluation(plan, candidate, case_id, attempt, success) do
    objectives = %{"task_success" => success, "requests" => 2.0}

    Profiles.task_evaluation(plan, candidate, case_id, objectives, %{
      "id" => "eval_#{candidate.id}_#{case_id}_#{attempt}",
      "observations" => %{"finish_reason" => ":end_turn", "attempt" => attempt}
    })
  end

  defp seed_profile, do: LemieuxTest.CodingProfile.quota(6, 512)
end
