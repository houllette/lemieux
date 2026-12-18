# Score matched investigator reports. Load ground truth only from the
# trusted local corpora. A report is data and never selects a grader.

alias Lemieux.Benchmark.Investigators
alias Lemieux.Benchmark.Investigators.{Facts, Verdict}

paths = System.argv()
if paths == [], do: raise(ArgumentError, "pass one or more report.json paths")

base = Path.expand("../../eval/corpus", __DIR__)

corpora =
  case System.get_env("LMX_INVESTIGATORS_CORPUS") do
    nil -> [Path.join(base, "investigators-v1") | Investigators.corpora(base)]
    corpus -> [Path.expand(corpus)]
  end

facts = Enum.reduce(corpora, %{}, &Map.merge(&2, Facts.load!(&1)))
reports = Enum.map(paths, &(&1 |> File.read!() |> JSON.decode!()))
verdict = Verdict.build!(reports, facts) |> Map.put("reports", paths)
out = Path.join(Path.dirname(hd(paths)), "verdict.json")
File.write!(out, JSON.encode!(verdict))

IO.puts(
  "| Strategy | Baseline | Pairs | Grounded | Median ms | P95 ms | Total tokens | Lost runs | Gate | Evidence |"
)

IO.puts("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")

for {name, comparison} <- Enum.sort(verdict["comparisons"]) do
  arm = comparison["variant"]

  columns = [
    name,
    comparison["control"],
    comparison["matched"],
    arm["grounded"],
    arm["median_wall_ms"],
    arm["p95_wall_ms"],
    arm["total_tokens"],
    arm["lost_runs"],
    comparison["gate"]["met"],
    comparison["decision"]["verdict"]
  ]

  IO.puts(
    "| " <>
      Enum.map_join(columns, " | ", fn value ->
        if is_nil(value), do: "unknown", else: to_string(value)
      end) <> " |"
  )
end

IO.puts("Family effects, per-case evidence and gate details saved in #{out}")
