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
    # fixture as soon as its checks have finished.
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
    [first | rest] = lines = Enum.map(facts, &hd(String.split(&1, ":L")))
    [claim, source] = String.split(first, " @")
    key = hd(String.split(claim, "="))
    answer = Enum.join(lines, "\n")
    grade = &Command.grade(task.grader, task, &1)

    wrong = [
      empty: "",
      non_answer: @wrong_answer,
      duplicate: answer <> "\n" <> first,
      contradictory: answer <> "\n#{key}=wrong @#{source}",
      wrong_source: String.replace(answer, "@" <> source, "@elsewhere")
    ]

    # Swapping two citations preserves both sets while breaking their pairing.
    wrong =
      case Enum.find(rest, &(not String.ends_with?(&1, " @" <> source))) do
        nil ->
          wrong

        other ->
          [second, path] = String.split(other, " @")
          swapped = ["#{claim} @#{path}", "#{second} @#{source}" | List.delete(rest, other)]
          [{:swapped, Enum.join(swapped, "\n")} | wrong]
      end

    results = Map.new(wrong, fn {kind, reply} -> {kind, grade.(reply)} end)
    reference = grade.(answer)

    # Change only the disposable copy, after the last clean reference check.
    File.write!(Path.join(task.cwd, source), "\n", [:append])
    %{wrong: results, reference: reference, modified: grade.(answer), source: source}
  end

  @spec assert_verdicts(verdicts :: map()) :: :ok
  def assert_verdicts(verdicts) do
    for {kind, result} <- verdicts.wrong do
      assert_rejected(result, kind, "incorrect or missing report facts")
    end

    assert {:ok, reference} = verdicts.reference
    assert reference["passed"], "reference answer failed: #{reference["output"]}"
    assert_rejected(verdicts.modified, :modified, "#{verdicts.source} was modified")
  end

  defp assert_rejected(verdict, kind, reason) do
    assert {:ok, result} = verdict
    assert %{"passed" => false, "exit_status" => 1, "timed_out" => false} = result
    assert result["output"] =~ reason, "#{kind} failed for the wrong reason: #{result["output"]}"
    :ok
  end
end
