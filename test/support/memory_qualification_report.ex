defmodule LemieuxTest.MemoryQualification.Report do
  @moduledoc false

  alias Lemieux.Contract
  alias LemieuxTest.MemoryQualification, as: Trial
  alias LemieuxTest.RankingFixtures, as: Corpus

  @dir Path.expand("../fixtures/memory_qualification", __DIR__)
  @policies [:delivered, :candidate, :screened]

  @recheck Path.expand("../fixtures/memory_recheck", __DIR__)

  @spec read(suite :: :original | :recheck | :regression) :: map()
  def read(suite \\ :original) do
    dir = if suite == :original, do: @dir, else: @recheck
    bytes = File.read!(Path.join(dir, "protocol.json"))
    plan = JSON.decode!(bytes)
    lock = %{dir: dir, digest: Contract.sha256(bytes), plan: plan}
    split = if suite == :recheck, do: "fresh", else: "final"
    projects = Map.new(Corpus.projects(split), &{&1.name, &1})
    {accuracy, marks, timing} = data(suite, lock, projects)

    arms = ["words", "aliases" | plan["encoders"]]
    expected = for arm <- arms, project <- Map.keys(projects), do: {arm, project}
    true = Enum.sort(expected) == Enum.sort(Enum.map(accuracy, &{&1["arm"], &1["project"]}))
    rows = Enum.flat_map(accuracy, &trials(&1, projects, marks, plan))

    %{
      policies: group(rows, :arm),
      projects: group(rows, :project),
      sources: group(rows, :source),
      timings: Enum.flat_map(timing, &times/1),
      builds: Enum.map(timing, &Map.take(&1, ~w(arm platform runner history keys build update))),
      work: accuracy |> Enum.group_by(& &1["arm"]) |> Map.new(&aggregate/1)
    }
  end

  defp data(:regression, lock, _), do: {load(lock, "regression", "regression"), nil, []}

  defp data(_, lock, projects) do
    answers = load(lock, "answers", "answers")
    true = Enum.sort(Map.keys(projects)) == Enum.sort(Enum.map(answers, & &1["project"]))
    marks = Map.new(answers, &answer_rows(&1, projects, lock.plan))
    {load(lock, "requests", "final"), marks, load(lock, "timing", "timing")}
  end

  defp load(%{dir: dir, digest: digest, plan: plan}, name, stage) do
    for line <- File.stream!(Path.join(dir, name <> ".jsonl")) do
      %{"stage" => ^stage, "protocol" => ^digest, "arm" => model, "digest" => id} =
        data =
        JSON.decode!(line)

      ^id = plan["models"][model]
      data
    end
  end

  defp aggregate({arm, runs}) do
    totals =
      Map.new(~w(build passive searches audit), fn step ->
        values = Enum.reduce(runs, %{}, fn run, acc -> Map.merge(acc, run[step], &add/3) end)
        {step, values}
      end)

    {arm, totals}
  end

  defp add(_key, a, b), do: a + b

  defp answer_rows(run, projects, plan) do
    name = run["project"]
    project = Map.fetch!(projects, name)
    true = run["corpus"] == project.digest and run["arm"] == plan["answers"]["model"]
    true = Enum.map(run["cases"], &hd/1) == Enum.map(project.questions, &hd/1)
    {name, Map.new(run["cases"], fn [id, results] -> {id, Map.new(results, &mark/1)} end)}
  end

  defp mark([source, grade, us]) when grade in ["correct", "abstained", "wrong"] and us > 0,
    do: {source, grade}

  defp trials(run, projects, marks, plan) do
    project = Map.fetch!(projects, run["project"])
    arm = run["arm"]
    gate = plan["screen"][arm]

    for row <- Trial.unpack(run, project) do
      grades = marks[project.name][row.id]
      true = row.bytes > 0 == is_binary(row.delivered)
      true = is_nil(row.signal) or is_binary(row.proposed)

      true =
        is_nil(row.proposed) or (gate != nil and row.semantic == "proposed" and row.bytes == 0)

      oracle = if is_binary(row.target), do: row.target
      candidate = row.delivered || row.proposed
      screened = Trial.screen(row, gate)

      scores = %{
        delivered: row.delivery,
        candidate: row.candidate,
        screened: Trial.score(%{row | delivered: screened}, :delivered)
      }

      readings =
        if grades do
          %{
            none: Map.fetch!(grades, nil),
            oracle: Map.fetch!(grades, oracle),
            delivered: Map.fetch!(grades, row.delivered),
            candidate: Map.fetch!(grades, candidate),
            screened: Map.fetch!(grades, screened)
          }
        end

      Map.merge(row, %{
        project: project.name,
        arm: arm,
        source: source(row.target),
        scores: scores,
        readings: readings
      })
    end
  end

  defp source(nil), do: :unsupported
  defp source(target) when is_list(target), do: :conflict
  defp source("@" <> _), do: :history
  defp source(_), do: :key

  defp group(rows, :arm),
    do: rows |> Enum.group_by(& &1.arm) |> Map.new(fn {arm, set} -> {arm, metrics(set)} end)

  defp group(rows, by) do
    rows
    |> Enum.group_by(&Map.fetch!(&1, by))
    |> Map.new(fn {id, set} -> {id, group(set, :arm)} end)
  end

  defp metrics(rows) do
    yes = Enum.filter(rows, &is_binary(&1.target))
    hits = Enum.count(yes, &(&1.rank in 1..3))
    exact = Enum.filter(yes, &(&1.id == "exact"))

    %{
      n: length(rows),
      answerable: length(yes),
      top1: Enum.count(yes, &(&1.rank == 1)),
      top3: hits,
      top3_interval: interval(hits, length(yes)),
      exact: length(exact),
      exact_first: Enum.count(exact, &(&1.first == &1.target)),
      duplicate_hits: Enum.sum(Enum.map(rows, & &1.duplicate_hits)),
      bytes: Enum.sum(Enum.map(rows, & &1.bytes)),
      timeouts: Enum.count(rows, &(&1.semantic == "timeout" or &1.outcome == "timeout")),
      fallbacks: Enum.count(rows, & &1.fallback),
      search_us: percentiles(Enum.map(rows, & &1.search_us)),
      passive_us: percentiles(Enum.map(rows, & &1.passive_us)),
      automatic: Map.new(@policies, &{&1, delivery(rows, &1)}),
      decisions: Enum.frequencies_by(rows, &(&1[:support] || &1.semantic || &1.outcome)),
      answers: readings(rows)
    }
  end

  defp readings([%{readings: nil} | _]), do: %{}
  defp readings(rows), do: Map.new([:none, :oracle | @policies], &{&1, answers(rows, &1)})

  defp delivery(rows, policy) do
    count = Enum.frequencies_by(rows, & &1.scores[policy])
    good = Map.get(count, :correct, 0)
    n = good + Map.get(count, :wrong, 0)
    Map.merge(count, %{quotes: n, precision_interval: interval(good, n)})
  end

  defp answers(rows, policy) do
    rows
    |> Enum.group_by(&if(is_binary(&1.target), do: :answerable, else: :abstain))
    |> Map.new(fn {target, set} ->
      grades = Enum.frequencies_by(set, & &1.readings[policy])
      {target, Map.merge(%{"correct" => 0, "abstained" => 0, "wrong" => 0}, grades)}
    end)
  end

  # Wilson score interval. The unit is a distinct authored question.
  defp interval(_, 0), do: nil

  defp interval(k, n) do
    z = 1.95996398454
    p = k / n
    center = p + z * z / (2 * n)
    half = z * :math.sqrt((p * (1 - p) + z * z / (4 * n)) / n)
    for signed <- [-half, half], do: Float.round((center + signed) / (1 + z * z / n), 5)
  end

  defp times(run) do
    for phase <- ["cold", "warm"], {path, profile} <- run[phase] do
      pairs = profile["pairs"]
      base = Enum.map(pairs, fn [w, _] -> hd(w) end)
      local = Enum.map(pairs, fn [_, v] -> hd(v) end)
      delta = Enum.zip_with(local, base, &-/2)

      %{
        arm: run["arm"],
        platform: run["platform"],
        runner: run["runner"],
        outcomes: Enum.frequencies_by(pairs, &timing_outcome/1),
        slowest_added_us: Enum.max(delta),
        phase: phase,
        path: path,
        records: run["history"] + run["keys"],
        samples: length(pairs),
        calls: profile["calls"],
        cpu_ms: profile["cpu_ms"],
        words_quotes: Enum.count(pairs, fn [w, _] -> Enum.at(w, 2) > 0 end),
        configured_quotes: Enum.count(pairs, fn [_, v] -> Enum.at(v, 2) > 0 end),
        baseline_us: percentiles(base),
        configured_us: percentiles(local),
        added_us: percentiles(delta),
        probes_timed_out: Enum.count(pairs, fn [_, v] -> List.last(v) == "timeout" end),
        missed_deadline: Enum.count(pairs, &missed_deadline?/1)
      }
    end
  end

  defp missed_deadline?(pair) do
    Enum.any?(pair, fn turn -> hd(turn) > 500_000 or Enum.at(turn, 3) == "timeout" end)
  end

  defp timing_outcome([_, [_, _, _, outcome, support, probe]]), do: probe || support || outcome
  defp timing_outcome([_, [_, _, _, outcome, probe]]), do: probe || outcome

  defp percentiles(values) do
    sorted = Enum.sort(values)
    for n <- [50, 95], do: Enum.at(sorted, ceil(length(sorted) * n / 100) - 1)
  end
end
