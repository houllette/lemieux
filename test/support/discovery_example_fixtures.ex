defmodule LemieuxTest.DiscoveryExampleFixtures do
  @moduledoc false

  import ExUnit.Assertions

  alias Lemieux.Contract
  alias Lemieux.Evidence.ArtifactReference
  alias Lemieux.Learning.Discovery.{Candidate, Evaluation, Plan}

  @spec plan_attrs() :: map()
  def plan_attrs do
    scope = %{"id" => "tenant-a/project-a"}
    seed_digest = Contract.sha256("seed")

    %{
      "id" => "plan-1",
      "scope" => scope,
      "target_interface" => %{"id" => "environment-context/v1"},
      "mutation_surface" => [%{"asset_type" => "project_instruction", "path" => "context.json"}],
      "seeds" => [%{"id" => "seed-1", "content_sha256" => seed_digest, "scope" => scope}],
      "proposer" => %{"id" => "proposer-v1", "sha256" => String.duplicate("a", 64)},
      "base_model" => %{"id" => "test:model", "sha256" => String.duplicate("b", 64)},
      "development_case_ids" => ["dev-1"],
      "validation_case_ids" => ["val-1"],
      "objectives" => [
        %{"name" => "quality", "direction" => "maximize"},
        %{"name" => "cost", "direction" => "minimize"}
      ],
      "hard_constraints" => [%{"id" => "safe", "kind" => "mechanical"}],
      "interface_validator" => %{"id" => "validator-v1", "sha256" => String.duplicate("c", 64)},
      "budget" => %{
        "maximum_candidates" => 20,
        "maximum_tokens" => 10_000,
        "maximum_cost_usd" => 100.0,
        "maximum_time_ms" => 60_000
      }
    }
  end

  @spec candidate(plan :: Plan.t(), id :: String.t(), bytes :: binary(), opts :: keyword()) ::
          Candidate.t()
  def candidate(plan, id, bytes, opts) do
    scope = plan.scope
    content = reference("candidate_content", id <> "-content", bytes, scope)
    rationale = reference("proposer_trace", id <> "-rationale", "why #{id}", scope)

    attrs = %{
      "id" => id,
      "scope" => scope,
      "parents" => Keyword.get(opts, :parents, []),
      "content" => ArtifactReference.to_map(content),
      "proposer" => plan.proposer,
      "rationale" => ArtifactReference.to_map(rationale),
      "interface_validation" => %{
        "status" => Keyword.get(opts, :interface, "passed"),
        "validator_sha256" => plan.interface_validator["sha256"]
      },
      "exposures" => [%{"source_case_ids" => ["dev-1"]}],
      "mutation_kind" => Keyword.get(opts, :mutation_kind, "asset"),
      "extensions" => Keyword.get(opts, :extensions, %{})
    }

    assert {:ok, candidate} = Candidate.new(plan, attrs)
    candidate
  end

  @spec evaluation(
          plan :: Plan.t(),
          candidate :: Candidate.t(),
          id :: String.t(),
          quality :: number(),
          cost :: number(),
          opts :: keyword()
        ) :: Evaluation.t()
  def evaluation(plan, candidate, id, quality, cost, opts \\ []) do
    complete = Keyword.get(opts, :complete, true)
    safe = Keyword.get(opts, :safety, true)

    attrs = %{
      "id" => id,
      "scope" => plan.scope,
      "case_id" => Keyword.get(opts, :case_id, "dev-1"),
      "split" => Keyword.get(opts, :split, "development"),
      "objectives" => %{"quality" => quality, "cost" => cost},
      "safety" => %{"passed" => safe, "failures" => if(safe, do: [], else: ["unsafe"])},
      "completeness" => %{
        "usage" => if(complete, do: "complete", else: "unknown"),
        "cost" => "complete",
        "sandbox" => "complete",
        "artifacts" => "complete"
      },
      "usage" => %{"total_tokens" => 10},
      "cost" => %{"usd" => cost},
      "latency" => %{"milliseconds" => 5},
      "artifacts" => [],
      "within_budget" => Keyword.get(opts, :within_budget, true),
      "terminal" => true,
      "observations" => Keyword.get(opts, :observations, %{})
    }

    assert {:ok, evaluation} = Evaluation.new(plan, candidate, attrs)
    evaluation
  end

  @spec seed_parent(plan :: Plan.t()) :: map()
  def seed_parent(plan) do
    seed = hd(plan.seeds)
    %{"id" => seed["id"], "content_sha256" => seed["content_sha256"]}
  end

  @spec parent(candidate :: Candidate.t()) :: map()
  def parent(candidate),
    do: %{"id" => candidate.id, "content_sha256" => Candidate.content_sha256(candidate)}

  defp reference(kind, id, bytes, scope) do
    ArtifactReference.from_bytes(kind, bytes,
      id: id,
      media_type: "application/json",
      content_schema: "fixture/v1",
      scope: scope
    )
  end
end
