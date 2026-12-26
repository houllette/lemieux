defmodule LemieuxTest.InvestigatorGrader do
  @moduledoc false
  import ExUnit.Assertions
  alias Lemieux.Benchmark.Grader.Command

  @wrong_answer "I could not determine the answer from the files in this repository."

  @spec run(tasks :: [Lemieux.Benchmark.Task.t()], facts :: map()) :: map()
  def run(tasks, facts) do
    tasks
    |> Task.async_stream(&run_task(&1, Map.fetch!(facts, &1.id)),
      max_concurrency: min(4, System.schedulers_online()),
      ordered: false,
      timeout: :timer.minutes(3)
    )
    |> Map.new(fn {:ok, verdict} -> verdict end)
  end

  defp run_task(task, facts) do
    # Five copies per task left over 21,000 files for one on_exit callback,
    # which timed out and invalidated the whole v2 corpus. Remove each
    # fixture as soon as its five read-only checks have finished.
    workspace = Path.join(System.tmp_dir!(), "lemieux-grader-" <> Lemieux.ID.generate())
    File.mkdir!(workspace)

    try do
      File.cp_r!(task.cwd, workspace)
      {task.id, verdicts(%{task | cwd: workspace}, facts)}
    after
      File.rm_rf!(workspace)
    end
  end

  defp verdicts(task, facts) do
    answer = Enum.map_join(facts, "\n", &hd(String.split(&1, ":L")))
    [claim, path] = facts |> hd() |> String.split(" @")
    key = claim |> String.split("=") |> hd()
    source = hd(String.split(path, ":L"))

    # The reference answer runs last. Its grader also checks the fixture
    # checksums, so an earlier run changing an input fails this case.
    replies = [
      empty: "",
      non_answer: @wrong_answer,
      contradictory: answer <> "\n#{key}=wrong @#{source}",
      wrong_source: String.replace(answer, "@" <> source, "@elsewhere"),
      reference: answer
    ]

    for {kind, reply} <- replies, into: %{} do
      {kind, Command.grade(task.grader, task, reply)}
    end
  end

  @spec assert_verdicts(verdicts :: map()) :: :ok
  def assert_verdicts(verdicts) do
    for kind <- [:empty, :non_answer, :contradictory, :wrong_source] do
      assert {:ok, result} = Map.fetch!(verdicts, kind)
      assert %{"passed" => false, "exit_status" => 1, "timed_out" => false} = result

      assert result["output"] =~ "incorrect or missing report facts",
             "#{kind} failed for the wrong reason: #{result["output"]}"
    end

    assert {:ok, reference} = Map.fetch!(verdicts, :reference)
    assert reference["passed"], "reference answer failed: #{reference["output"]}"
    :ok
  end
end
