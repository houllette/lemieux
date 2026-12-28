defmodule Lemieux.Learning.Discovery.ConfirmTest do
  use ExUnit.Case, async: true

  alias Lemieux.Benchmark.Corpus.Exposure
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime.Evaluation, as: CLI
  alias Lemieux.Experiment.Plan, as: ExperimentPlan
  alias Lemieux.JobBudget
  alias Lemieux.Learning.Controller
  alias Lemieux.Learning.Discovery.Campaign
  alias Lemieux.Learning.Discovery.Confirm
  alias Lemieux.Learning.Proposer
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias LemieuxTest.DiscoveryConfig
  alias LemieuxTest.DiscoveryScript, as: Script
  alias Mix.Tasks.Lemieux.Discovery, as: DiscoveryTask

  @moduletag :tmp_dir

  # The seed fails prompts naming a hard case. IMPROVED passes them.
  # Record every request to check the model swap and refused runs.
  defp provider_factory(log, prefix \\ []) do
    Script.factory(fn n, request ->
      Agent.update(log, &[request.model | &1])
      prefix ++ turn(n, request)
    end)
  end

  defp turn(1, request) do
    case Script.role(request) do
      :critic ->
        Script.accept()

      :evolver ->
        Script.edit(seed_profile())

      :candidate ->
        Script.solve(request, "hard case")
    end
  end

  defp turn(2, request) do
    case Script.role(request) do
      :evolver ->
        Script.manifest(["dev-2"], hypothesis: "The edit fixes the hard cases.")

      _other ->
        Scripted.complete("done")
    end
  end

  defp turn(3, _request), do: Scripted.complete("Proposed.")

  setup %{tmp_dir: tmp_dir} do
    fixture = LemieuxTest.Paths.directory!(tmp_dir, "fixture")

    File.write!(Path.join(fixture, "README.md"), "fixture\n")

    tasks =
      [
        {"dev-1", "easy", "dev-a"},
        {"dev-2", "hard case", "dev-b"},
        {"val-1", "easy", "val"},
        {"hold-a1", "easy", "hold-a"},
        {"hold-a2", "easy", "hold-a"},
        {"hold-b1", "hard case", "hold-b"},
        {"hold-b2", "hard case", "hold-b"},
        {"hold-c1", "hard case", "hold-c"}
      ]
      |> Enum.map(fn {id, kind, cluster} ->
        DiscoveryConfig.result_task(id, kind, %{"cluster_id" => cluster, "tags" => ["discovery"]})
      end)

    manifest = Path.join(tmp_dir, "manifest.json")
    File.write!(manifest, JSON.encode!(%{"version" => 1, "tasks" => tasks}))
    {:ok, log} = Agent.start_link(fn -> [] end)

    config = [
      id: "confirm-test",
      manifest: manifest,
      seed_profile: seed_profile(),
      evolver_profile: Proposer.profile("test:model", quota: true),
      critic_profile: Proposer.critic_profile("test:model", quota: true),
      development_case_ids: ["dev-1", "dev-2"],
      validation_case_ids: ["val-1"],
      search: %{"seed" => 3, "fidelity_tiers" => [2]},
      budget: DiscoveryConfig.budget(2, 1_000_000),
      provider: provider_factory(log),
      output_dir: Path.join(tmp_dir, "campaign"),
      benchmark: [max_concurrency: 1]
    ]

    {:ok, result} = Campaign.run(config)
    [seed, improved] = result.candidates
    %{config: config, log: log, seed: seed, improved: improved}
  end

  test "the confirmation command reports both arms and leaves the candidate inactive", ctx do
    alias Mix.Tasks.Lemieux.Discovery.Confirm, as: ConfirmTask
    path = DiscoveryConfig.write(ctx.tmp_dir, ctx.config)

    assert_raise Mix.Error, ~r/Confirmation could not complete/, fn ->
      ConfirmTask.run([path, "absent"])
    end

    output =
      ExUnit.CaptureIO.capture_io(fn ->
        ConfirmTask.run([
          path,
          ctx.improved.id,
          "--model",
          "test:target",
          "--legacy-rule",
          "--minimum-pairs",
          "2",
          "--minimum-effect",
          "0.1"
        ])
      end)

    assert output =~ "Confirmation of #{ctx.improved.id}: pass"
    assert output =~ "control #{ctx.seed.id}, variant #{ctx.improved.id}, model test:target"
    assert output =~ "Cluster pairs:"
    assert output =~ "Resources:"
    assert output =~ "nothing is activated"
    assert File.dir?(Path.join(ctx.config[:output_dir], "confirmations"))
  end

  test "resuming a completed campaign names the archive and does not call the provider", ctx do
    path = DiscoveryConfig.write(ctx.tmp_dir, ctx.config)
    calls = Agent.get(ctx.log, &length/1)

    error =
      assert_raise Mix.Error, ~r/not_resumable, :completed/, fn ->
        DiscoveryTask.run([path, "--resume"])
      end

    assert Exception.message(error) =~ ctx.config[:output_dir]
    assert Agent.get(ctx.log, &length/1) == calls
  end

  test "confirmation shares a reserved allocation and preserves both preregistered arms", ctx do
    Agent.update(ctx.log, fn _ -> [] end)

    provider = provider_factory(ctx.log, [{:usage, %{"input_tokens" => 2, "output_tokens" => 2}}])

    config = controlled(ctx, provider, fn _ -> 10 end)
    allocation = %{requests: 20, tokens: 1000, time_ms: 10_000, cost_usd: nil}

    assert {:ok, result} =
             Confirm.run(config, ctx.improved.id,
               model: "test:target",
               stopping_rule: %{"minimum_pairs" => 2, "confidence" => 0.9},
               max_requests_per_attempt: 2,
               controller_allocation: allocation
             )

    assert result["verdict"] == "pass"
    assert length(result["pairs"]) == 3
    snapshot = Controller.snapshot(config[:controller])
    assert snapshot["job_budget"]["requests"] == 20
    assert snapshot["accounting"]["tokens"] == 80
    assert Agent.get(ctx.log, &Enum.uniq/1) == ["test:target"]
  end

  test "a controller refusal cannot become a task-quality confirmation", ctx do
    Agent.update(ctx.log, fn _ -> [] end)
    config = controlled(ctx, provider_factory(ctx.log), fn _ -> nil end)

    assert {:error, :non_terminal_attempt} =
             Confirm.run(config, ctx.improved.id,
               max_requests_per_attempt: 2,
               controller_allocation: %{
                 requests: 20,
                 tokens: 1000,
                 time_ms: 10_000,
                 cost_usd: nil
               }
             )

    assert Agent.get(ctx.log, & &1) == []
  end

  defp controlled(ctx, provider, bound) do
    budget = start_supervised!({JobBudget, max_requests: 20})

    controller =
      start_supervised!(
        {Controller,
         job_id: "confirmation",
         job_budget: budget,
         max_tokens: 1000,
         max_time_ms: 100_000,
         cost_mode: :quota,
         learning: [max_requests: 20, max_tokens: 1000, max_time_ms: 10_000, max_cost_usd: nil]}
      )

    ctx.config
    |> Keyword.put(:provider, provider)
    |> Keyword.put(:controller, controller)
    |> Keyword.put(:token_bound, bound)
  end

  test "confirms a frontier member on holdout clusters with both arms on the target model", ctx do
    Agent.update(ctx.log, fn _ -> [] end)

    assert {:ok, result} =
             Confirm.run(ctx.config, ctx.improved.id,
               model: "test:target",
               stopping_rule: %{"minimum_pairs" => 2, "confidence" => 0.9},
               minimum_effect: 0.1
             )

    assert result["verdict"] == "pass"

    assert result["arms"] == %{
             "control" => ctx.seed.id,
             "variant" => ctx.improved.id,
             "model" => "test:target"
           }

    # Three holdout clusters, each a control/variant pair of cluster pass rates.
    assert length(result["pairs"]) == 3
    assert Enum.all?(result["pairs"], &(&1["variant"] == 1.0))
    assert Enum.map(result["pairs"], & &1["control"]) == [1.0, 0.0, 0.0]
    refute Map.has_key?(result["per_case"], "dev-1")
    refute Map.has_key?(result["per_case"], "val-1")

    # Every confirmation session ran on the target model, never the search model.
    models = ctx.log |> Agent.get(& &1) |> Enum.uniq()
    assert models == ["test:target"]

    dir = Path.join([ctx.config[:output_dir], "confirmations", ctx.improved.id])
    assert {:ok, plan} = ExperimentPlan.decode(File.read!(Path.join(dir, "experiment-plan.json")))
    assert plan.variant["digest"] == ctx.improved.content.sha256
    assert plan.control["confirmation_model"] == "test:target"
    assert plan.control["search_model"] == "test:model"
    # A quota search profile stays quota unless the caller declares a metered target.
    assert plan.control["variant"] == ["model"]

    assert plan.sample["holdout_case_ids"] == [
             "hold-a1",
             "hold-a2",
             "hold-b1",
             "hold-b2",
             "hold-c1"
           ]

    assert plan.provenance["discovery"]["candidate_id"] == ctx.improved.id

    assert {:ok, exposure} = Exposure.decode(File.read!(Path.join(dir, "exposure.json")))
    assert exposure.consumer_role == "confirmation_evaluator"
    assert Enum.sort(exposure.direct_case_ids) == plan.sample["holdout_case_ids"]
    assert File.exists?(Path.join(dir, "decision.json"))
    assert File.exists?(Path.join(dir, "report.json"))

    # The directory is single-use.
    assert {:error, {:confirmation_dir_exists, _dir}} =
             Confirm.run(ctx.config, ctx.improved.id, model: "test:target")
  end

  test "the e-process default keeps sampling when three clusters cannot be decisive", ctx do
    assert {:ok, result} = Confirm.run(ctx.config, ctx.improved.id, model: "test:target")
    assert result["verdict"] == "inconclusive"
    assert result["reason"] == "e_process_continue"
    assert result["quality"]["holdout"]["e_process"]["pairs"] == 3
    improvement = result["quality"]["holdout"]["e_process"]["improvement"]
    assert is_number(improvement) and improvement > 1.0
  end

  test "holdout cases must be unseen, clustered, and at least two clusters", ctx do
    assert {:error, {:holdout_case_exposed_to_search, "dev-1"}} =
             Confirm.prepare(ctx.config, ctx.improved.id, holdout_case_ids: ["dev-1", "hold-a1"])

    assert {:error, :fewer_than_two_holdout_clusters} =
             Confirm.prepare(ctx.config, ctx.improved.id,
               holdout_case_ids: ["hold-a1", "hold-a2"]
             )

    assert {:error, {:unknown_candidate, "ghost"}} = Confirm.prepare(ctx.config, "ghost")

    {:ok, metered} =
      Confirm.prepare(ctx.config, ctx.improved.id,
        model: "test:target",
        usage_mode: "metered",
        max_cost_per_attempt_usd: 0.05
      )

    assert "quota_to_metered" in metered.plan.control["variant"]
    assert metered.variant_profile["options"]["max_cost_usd"] == 0.05
    refute Map.has_key?(metered.variant_profile["options"], "max_requests")

    assert {:error, :live_campaign_requires_allow_live} =
             Confirm.run(
               Keyword.put(ctx.config, :provider, {Script.NotScripted, %{}}),
               ctx.improved.id
             )
  end

  defp seed_profile, do: LemieuxTest.CodingProfile.quota(6, 512)

  test "effective CLI discovery and confirmation retain the same host and explicit lane", ctx do
    {config, seed, improved} = cli_campaign(ctx)

    assert {:ok, result} =
             Confirm.run(config, improved.id,
               stopping_rule: %{"minimum_pairs" => 2, "confidence" => 0.9}
             )

    assert result["verdict"] == "pass"
    assert length(result["runtime_qualifications"]) == 10

    assert Enum.all?(
             result["runtime_qualifications"],
             &(&1["qualification"]["lane"] == "effective_lmx")
           )

    controls = Enum.filter(result["runtime_qualifications"], &(&1["arm"] == "control"))
    variants = Enum.filter(result["runtime_qualifications"], &(&1["arm"] == "variant"))

    for rows <- [controls, variants] do
      assert Enum.sort(Enum.map(rows, & &1["case_id"])) ==
               ~w(hold-a1 hold-a2 hold-b1 hold-b2 hold-c1)
    end

    assert Enum.all?(controls, &(&1["qualification"]["intentional_changes"] == %{}))

    assert Enum.all?(
             variants,
             &is_binary(&1["qualification"]["intentional_changes"]["system_suffix"])
           )

    assert result["arms"]["control"] == seed.id

    assert {:error, :confirmation_runtime_changed} =
             Confirm.run(Keyword.drop(config, [:runtime_factory, :runtime_identity]), improved.id,
               suffix: "wrong-lane"
             )

    assert {:error, :campaign_runtime_changed} =
             Campaign.resume(Keyword.drop(config, [:runtime_factory, :runtime_identity]))

    assert {:error, :runtime_identity_required} =
             Campaign.plan(Keyword.delete(config, :runtime_identity), String.duplicate("a", 64))
  end

  test "effective confirmation rejects absent runtime evidence", ctx do
    {config, _seed, improved} = cli_campaign(ctx)

    confirm_config = Keyword.delete(config, :seed_profile)

    assert {:ok, result} =
             Confirm.run(confirm_config, improved.id,
               stopping_rule: %{"minimum_pairs" => 2, "confidence" => 0.9}
             )

    assert result["verdict"] == "pass"

    {:ok, frozen} =
      Confirm.prepare(confirm_config, improved.id,
        suffix: "stripped-runtime",
        stopping_rule: %{"minimum_pairs" => 2, "confidence" => 0.9}
      )

    report = Path.join(String.replace_suffix(frozen.dir, "-stripped-runtime", ""), "report.json")
    original = report |> File.read!() |> JSON.decode!()

    stripped =
      Map.update!(original, "results", fn rows ->
        Enum.map(
          rows,
          &Map.update!(&1, "observation", fn o -> Map.delete(o, "runtime_qualification") end)
        )
      end)

    assert {:error, :invalid_runtime_evidence} = Confirm.evaluate(frozen, stripped)

    for mutate <- [
          fn observation ->
            put_in(observation, ["runtime_qualification", "lane"], "profile_only")
          end,
          fn observation ->
            put_in(observation, ["runtime_qualification", "effective", "model"], "other:model")
          end,
          fn observation -> Map.put(observation, "transcript", []) end,
          fn observation ->
            Map.update!(observation, "transcript", fn entries ->
              Enum.map(entries, fn entry ->
                if entry["type"] == "request",
                  do: put_in(entry, ["payload", "model"], "other:model"),
                  else: entry
              end)
            end)
          end
        ] do
      corrupt =
        Map.update!(
          original,
          "results",
          &Enum.map(&1, fn row -> Map.update!(row, "observation", mutate) end)
        )

      assert {:error, :invalid_runtime_evidence} = Confirm.evaluate(frozen, corrupt)
    end
  end

  defp cli_campaign(ctx) do
    {:ok, options} =
      Options.parse([
        "--config",
        "none",
        "--no-delegate",
        "--permission-mode",
        "off",
        "--model",
        "test:model"
      ])

    host = [
      cwd: ctx.tmp_dir,
      supervisor: LemieuxTest.SessionFixtures.new_runtime(),
      provider: Scripted.new([]),
      store: JSONL.new(Path.join(ctx.tmp_dir, "cli-sessions")),
      max_requests: 3
    ]

    {:ok, prepared} = CLI.prepare(options, host, surface: ["system_suffix"])

    factory =
      CLI.factory(options, host, parent_profile: seed_profile(), surface: ["system_suffix"])

    config =
      Keyword.merge(ctx.config,
        output_dir: Path.join(ctx.tmp_dir, "cli-campaign"),
        runtime_factory: factory,
        runtime_identity: CLI.identity(prepared)
      )

    assert {:ok, campaign} = Campaign.run(config)
    [seed, improved] = campaign.candidates

    assert MapSet.new(campaign.evaluations, & &1.candidate_id) ==
             MapSet.new([seed.id, improved.id])

    assert Enum.all?(
             campaign.evaluations,
             &(&1.observations["runtime_qualification"]["lane"] == "effective_lmx")
           )

    {config, seed, improved}
  end
end
