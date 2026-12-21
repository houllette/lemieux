defmodule Lemieux.CLI.ProjectMemory.RecallEvaluationTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.ProjectMemory.Index
  alias LemieuxTest.{RankingFixtures, RecallEvaluation, RecallFixtures}

  @tag :tmp_dir
  @tag timeout: :timer.minutes(3)
  test "development cases deliver current quotes and withhold unsupported and conflicting ones",
       %{tmp_dir: tmp} do
    runtime = :"lmx_eval_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    # Keep at least the number of correct deliveries achieved by the
    # previous local word policy on each fixed development project.
    floors = %{"billing" => 9, "release" => 12}
    projects = RankingFixtures.projects("development")
    assert Enum.sort(Enum.map(projects, & &1.name)) == Enum.sort(Map.keys(floors))

    for project <- projects do
      c =
        RecallFixtures.workspace(Path.join(tmp, project.name), runtime,
          model: "hashed",
          factory: &RecallEvaluation.hashed/1
        )

      truth = RankingFixtures.seed(c, project, true)
      assert {:ok, _} = Index.reconcile(c.encoder)
      trials = Enum.map(project.questions, &RecallEvaluation.trial(c, project, truth, &1))

      assert Enum.count(trials, &(&1.delivery == :correct)) >= Map.fetch!(floors, project.name),
             inspect(Enum.map(trials, &{&1.id, &1.delivery, &1.outcome}))

      assert Enum.count(trials, &(&1.delivery == :abstain)) == 5

      for trial <- trials do
        refute trial.delivery == :wrong, inspect(trial)
        assert_verified(trial)
      end
    end
  end

  defp assert_verified(%{delivery: :correct} = trial) do
    assert trial.question == :answerable
    assert trial.bytes > 0
    assert trial.proposal == :none
    assert %{"entry_id" => _, "revision" => _} = trial.receipt
  end

  defp assert_verified(trial) do
    assert trial.bytes == 0
    assert is_nil(trial.receipt)
    assert trial.delivery == if(trial.question == :answerable, do: :miss, else: :abstain)
  end
end
