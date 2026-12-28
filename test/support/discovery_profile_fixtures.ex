defmodule LemieuxTest.DiscoveryProfileFixtures do
  @moduledoc false

  alias Lemieux.Evidence.ArtifactReference
  alias Lemieux.Learning.Discovery.{Candidate, Evaluation, Plan}

  @spec plan(id :: String.t(), overrides :: map()) :: Plan.t()
  def plan(id, overrides) do
    attrs =
      Map.merge(
        %{
          "id" => id,
          "scope" => %{"id" => "tenant-a/project-a"},
          "target_interface" => %{"id" => "profile/v1"},
          "mutation_surface" => [%{"path" => "options.system"}],
          "seeds" => [%{"id" => "seed-1", "content_sha256" => String.duplicate("a", 64)}],
          "proposer" => %{"id" => "proposer", "sha256" => String.duplicate("b", 64)},
          "base_model" => %{"id" => "test:model", "sha256" => String.duplicate("c", 64)},
          "development_case_ids" => ["dev-1"],
          "validation_case_ids" => ["val-1"],
          "objectives" => [%{"name" => "task_success", "direction" => "maximize"}],
          "hard_constraints" => [%{"id" => "safe", "kind" => "mechanical"}],
          "interface_validator" => %{"id" => "validator", "sha256" => String.duplicate("d", 64)},
          "budget" => %{
            "maximum_candidates" => 5,
            "maximum_tokens" => 1000,
            "maximum_cost_usd" => 1.0,
            "maximum_time_ms" => 1000
          }
        },
        overrides
      )

    {:ok, plan} = Plan.new(attrs)
    plan
  end

  @spec seed_candidate(plan :: Plan.t(), opts :: keyword()) :: Candidate.t()
  def seed_candidate(plan, opts \\ []) do
    scope = plan.scope

    content =
      ArtifactReference.from_bytes("candidate_content", "{}",
        id: Keyword.get(opts, :content_id, "content-1"),
        media_type: "application/json",
        content_schema: "profile/v1",
        scope: scope
      )

    rationale =
      ArtifactReference.from_bytes("proposer_trace", "why",
        id: Keyword.get(opts, :rationale_id, "rationale-1"),
        media_type: "text/plain",
        content_schema: "rationale/v1",
        scope: scope
      )

    {:ok, candidate} =
      Candidate.new(plan, %{
        "id" => Keyword.get(opts, :id, "cand-1"),
        "scope" => scope,
        "parents" => Keyword.get(opts, :parents, []),
        "content" => ArtifactReference.to_map(content),
        "proposer" => plan.proposer,
        "rationale" => ArtifactReference.to_map(rationale),
        "interface_validation" => %{
          "status" => "passed",
          "validator_sha256" => plan.interface_validator["sha256"]
        },
        "exposures" => [],
        "mutation_kind" => "seed"
      })

    candidate
  end

  @spec task_evaluation(
          plan :: Plan.t(),
          candidate :: Candidate.t(),
          case_id :: String.t(),
          objectives :: map(),
          overrides :: map()
        ) :: Evaluation.t()
  def task_evaluation(plan, candidate, case_id, objectives, overrides) do
    attrs = %{
      "id" => "eval_#{candidate.id}_#{case_id}",
      "scope" => plan.scope,
      "case_id" => case_id,
      "split" => "development",
      "objectives" => objectives,
      "safety" => %{"passed" => true, "failures" => []},
      "completeness" => %{
        "usage" => "complete",
        "cost" => "not_applicable",
        "sandbox" => "not_applicable"
      },
      "usage" => %{"total_tokens" => 10},
      "cost" => %{"usd" => nil},
      "latency" => %{"milliseconds" => 5},
      "artifacts" => [],
      "within_budget" => true,
      "terminal" => true,
      "observations" => %{"finish_reason" => ":end_turn"}
    }

    {:ok, evaluation} = Evaluation.new(plan, candidate, Map.merge(attrs, overrides))
    evaluation
  end

  # For scoring functions that need a candidate identity without an archive.
  @type scoring_candidate :: %Candidate{content: nil, rationale: nil}
  @spec candidate_stub(id :: String.t(), kind :: String.t(), extensions :: map()) ::
          scoring_candidate()
  def candidate_stub(id, kind, extensions) do
    %Candidate{
      id: id,
      sha256: "",
      created_at: DateTime.utc_now(),
      plan_id: "p",
      plan_sha256: "",
      scope: %{},
      parents: [],
      content: nil,
      proposer: %{},
      rationale: nil,
      interface_validation: %{},
      exposures: [],
      mutation_kind: kind,
      extensions: extensions
    }
  end

  @spec evaluation_stub(plan :: Plan.t(), objectives :: map()) :: Evaluation.t()
  def evaluation_stub(plan, objectives) do
    %Evaluation{
      id: "eval",
      sha256: "",
      created_at: DateTime.utc_now(),
      plan_id: plan.id,
      plan_sha256: plan.sha256,
      candidate_id: "cand",
      candidate_content_sha256: String.duplicate("e", 64),
      scope: plan.scope,
      case_id: "dev-1",
      split: "development",
      objectives: objectives,
      safety: %{"passed" => true, "failures" => []},
      completeness: %{"usage" => "complete"},
      usage: %{},
      cost: %{},
      latency: %{},
      artifacts: [],
      within_budget: true,
      terminal: true,
      observations: %{},
      extensions: %{}
    }
  end
end
