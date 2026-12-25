defmodule Lemieux.CLI.ProjectMemory.RecallEvaluationTest do
  # Score the quotes that reach the provider. A stalled lookup can look
  # like a safe abstention or cost a correct hit. Use the offline host's
  # budget and reject timeouts on both paths. AutomaticTest exercises the
  # default cutoff and scripts/measure_memory_recall.exs measures latency.
  use ExUnit.Case, async: false

  alias Lemieux.CLI.ProjectMemory.{Index, Ranking, Support}
  alias Lemieux.Memory.Terms
  alias LemieuxTest.{RankingFixtures, RecallEvaluation, RecallFixtures}

  # Test each quote by itself so another candidate cannot hide a bad
  # insertion behind a conflict. Literal lookup bypasses this selector.
  test "repeating a question in a key cannot make its quote support the answer" do
    for project <- RankingFixtures.projects("development"),
        [id, text, _] <- project.questions,
        [name, quote | opts] <- project.records,
        !List.first(opts, %{})["withdraw"] do
      query = %{text: text, words: Terms.query(text)}
      key = text |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")

      assert supported?(query, quote, String.slice(key, 0, 64)) ==
               supported?(query, quote, "opaque"),
             inspect({project.name, id, name})
    end
  end

  defp supported?(query, quote, key) do
    row = %{"key" => key, "kind" => "decision", "source_us" => 1, "excerpt" => quote}
    document = Ranking.key_document(row, query)
    match?({:ok, _, :words}, Support.choose([document], query, MapSet.new()))
  end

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
        RecallFixtures.offline_workspace(Path.join(tmp, project.name), runtime,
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
        refute "timeout" in [trial.outcome, trial.semantic], inspect(trial)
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
