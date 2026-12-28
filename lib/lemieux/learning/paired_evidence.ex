defmodule Lemieux.Learning.PairedEvidence do
  @moduledoc false

  alias Lemieux.Experiment.Decision

  # Comparing sorted lists also rejects duplicate attempts.
  @doc "Checks that every task and attempt has exactly one control and one variant."
  @spec complete?(tasks :: [map()], rows :: [map()], repetitions :: pos_integer()) :: boolean()
  def complete?(tasks, rows, repetitions) do
    expected =
      for task <- tasks,
          attempt <- 1..repetitions,
          runtime <- ~w(control variant),
          do: {task["id"], runtime, attempt}

    actual = Enum.map(rows, &{&1["task_id"], &1["runtime"], &1["attempt"]})
    Enum.sort(expected) == Enum.sort(actual)
  end

  @doc "Gives each cluster one pair of pass rates, combining related tasks and repetitions."
  @spec pairs(tasks :: [map()], rows :: [map()]) :: [map()]
  def pairs(tasks, rows) do
    tasks
    |> Enum.group_by(&get_in(&1, ["metadata", "cluster_id"]))
    |> Enum.sort()
    |> Enum.map(fn {_cluster, members} ->
      ids = Enum.map(members, & &1["id"])
      group = Enum.filter(rows, &(&1["task_id"] in ids))

      Map.new(~w(control variant), &{&1, pass_rate(group, &1)})
    end)
  end

  defp pass_rate(group, runtime) do
    runs = Enum.filter(group, &(&1["runtime"] == runtime))
    if runs == [], do: 0.0, else: Enum.count(runs, & &1["passed"]) / length(runs)
  end

  @doc "Lists critical task attempts where only the control passed."
  @spec critical_regressions(tasks :: [map()], rows :: [map()]) :: [map()]
  def critical_regressions(tasks, rows) do
    critical =
      tasks
      |> Enum.filter(&(get_in(&1, ["metadata", "critical"]) == true))
      |> Enum.map(& &1["id"])

    rows
    |> Enum.filter(&(&1["task_id"] in critical))
    |> Enum.group_by(&{&1["task_id"], &1["attempt"]})
    |> Enum.flat_map(fn {{id, attempt}, pair} ->
      values = Map.new(pair, &{&1["runtime"], &1["passed"]})

      if values["control"] and not values["variant"],
        do: [%{"case_id" => id, "attempt" => attempt}],
        else: []
    end)
  end

  @doc "Reports inconclusive evidence for unmet resource limits while preserving a failing verdict."
  @spec verdict(decision :: Decision.t(), resources :: map()) :: String.t()
  def verdict(decision, resources) do
    if resources["passed"] or decision.verdict in [:fail, :safety_failure, :critical_regression],
      do: to_string(decision.verdict),
      else: "inconclusive"
  end
end
