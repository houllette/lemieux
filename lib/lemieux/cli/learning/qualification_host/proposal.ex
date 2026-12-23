defmodule Lemieux.CLI.Learning.QualificationHost.Proposal do
  @moduledoc false

  alias Lemieux.Evidence.ArtifactReference
  alias Lemieux.Learning.Discovery.Digest
  alias Lemieux.Learning.Discovery.Plan

  @doc "Collects the plan and task evidence used to review a proposed change."
  @spec evidence(plan :: Plan.t(), original :: map(), task_request :: String.t()) :: map()
  def evidence(plan, original, task_request) do
    %{
      "operator" => "task_local",
      # A bounded transcript excerpt may omit the first user entry. Keep
      # the public task request explicit; private grading stays outside
      # the proposer, retry and selection paths.
      "task_request" => task_request,
      "failed_case_ids" => if(original.grade["passed"], do: [], else: plan.development_case_ids),
      "original_observation" => %{
        "answer" => original.observation["answer"],
        "grade" => original.grade,
        "transcript" =>
          Digest.excerpt(
            original.observation["transcript"] || [],
            max_bytes: 4096
          )
      }
    }
  end

  # The reference and the bytes must be built together. The host retains
  # these exact bytes so the discovery digest can verify its excerpts.
  @doc "Builds the evaluation inputs and associated file from the original task."
  @spec evaluation_input(plan :: Plan.t(), original :: map()) :: {map(), {String.t(), binary()}}
  def evaluation_input(plan, original) do
    bytes = JSON.encode!(original.observation["transcript"] || [])

    reference =
      ArtifactReference.from_bytes("transcript", bytes,
        scope: plan.scope,
        id: "original-" <> original.observation["session_id"],
        media_type: "application/json",
        content_schema: "lemieux.transcript.entries/v2"
      )

    usage = original.observation["usage"] || %{}
    known = is_integer(usage["input_tokens"]) and is_integer(usage["output_tokens"])

    attrs = %{
      "id" => "evaluation-" <> original.observation["session_id"],
      "scope" => plan.scope,
      "case_id" => hd(plan.development_case_ids),
      "split" => "development",
      "objectives" => %{"task_success" => original.grade["score"]},
      "safety" => %{
        "passed" => original.grade["safety_failures"] == [],
        "failures" => original.grade["safety_failures"]
      },
      "completeness" => %{
        "usage" => if(known, do: "complete", else: "unknown"),
        "cost" => "not_applicable",
        "sandbox" => "complete"
      },
      "usage" => usage,
      "cost" => %{"usd" => nil},
      "latency" => %{},
      "artifacts" => [ArtifactReference.to_map(reference)],
      "within_budget" => is_nil(original.observation["provider_error"]),
      "terminal" => original.observation["status"] in ~w(completed failed),
      "observations" =>
        Map.take(original.observation, ~w(status finish_reason provider_error))
        |> Map.put("independent_grade", original.grade)
    }

    {attrs, {reference.sha256, bytes}}
  end
end
