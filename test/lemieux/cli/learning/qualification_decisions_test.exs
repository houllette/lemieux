defmodule Lemieux.CLI.Learning.QualificationDecisionsTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.Learning.QualificationHost.Proposal
  alias Lemieux.CLI.Learning.QualificationHost.Selection
  alias Lemieux.Entry

  @policy %{
    support_policy: %{
      "id" => "experimental_mean/v2",
      "verified_ties" => true,
      "minimum_gain" => 0.1,
      "minimum_repetitions" => 2
    }
  }

  defp result(id) do
    %{
      observation: %{
        "session_id" => id,
        "status" => "completed",
        "answer" => "done",
        "usage" => %{"input_tokens" => 5, "output_tokens" => 1}
      },
      grade: %{"score" => 1.0, "passed" => true, "safety_failures" => []}
    }
  end

  test "a verified tie requires equal scores, complete usage and successful evidence" do
    original = result("original")
    candidate = result("candidate")

    assert Selection.select(@policy, candidate, original) == candidate
    assert Selection.select(%{}, candidate, original) == original

    for rejected <- [
          put_in(candidate.grade["score"], 0.75),
          put_in(candidate.grade["passed"], false),
          put_in(candidate.grade["safety_failures"], ["outside_workspace"]),
          put_in(candidate.observation["usage"], %{"input_tokens" => 1}),
          put_in(candidate.observation["status"], "cancelled"),
          put_in(candidate.observation["provider_error"], "interrupted")
        ] do
      assert Selection.select(@policy, rejected, original) == original
    end

    artifact = Map.put(@policy, :terminal_rule, :artifact_outcome)
    assert Selection.select(artifact, candidate, original) == original
  end

  test "an improvement must also pass the safety check" do
    original = put_in(result("original").grade["score"], 0.5)
    candidate = result("candidate")
    assert Selection.select(%{}, candidate, original) == candidate
    unsafe = put_in(candidate.grade["safety_failures"], ["outside_workspace"])
    assert Selection.select(%{}, unsafe, original) == original
  end

  test "the public proposal and retained artifact describe the same original attempt" do
    plan = %{scope: %{"id" => "study"}, development_case_ids: ["dev-1"]}

    entries = [
      Entry.new(:user, %{"text" => "original question"}) |> Entry.encode!() |> JSON.decode!()
    ]

    original =
      result("original")
      |> put_in([:observation, "transcript"], entries)
      |> put_in([:observation, "usage"], %{"input_tokens" => 42})
      |> put_in([:observation, "private"], "hidden")
      |> put_in([:grade, "passed"], false)

    evidence = Proposal.evidence(plan, original, "public task")
    assert evidence["task_request"] == "public task"
    assert evidence["failed_case_ids"] == ["dev-1"]
    assert evidence["original_observation"]["transcript"]["entry_count"] == 1
    refute inspect(evidence) =~ "hidden"

    {attrs, {sha, bytes}} = Proposal.evaluation_input(plan, original)
    assert JSON.decode!(bytes) == entries
    assert [%{"sha256" => ^sha, "scope" => %{"id" => "study"}}] = attrs["artifacts"]
    assert attrs["case_id"] == "dev-1"
    assert attrs["completeness"]["usage"] == "unknown"
    refute Map.has_key?(attrs["observations"], "private")
  end
end
