# MIX_ENV=test mix run scripts/measure_memory_recall.exs [--local MODEL --port PORT]
# Use --capacity alone to time a full CLI journal with a scripted encoder.
defmodule MeasureMemoryRecall do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.{Encoder, Index, Search}
  alias Lemieux.{Embeddings, ID}
  alias Lemieux.Extensions.Workspace.Containment
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.ProjectSearchFixtures
  alias LemieuxTest.RankingFixtures, as: Corpus
  alias LemieuxTest.RecallEvaluation, as: Evaluation
  alias LemieuxTest.RecallFixtures, as: Fixture

  @spec main(args :: [String.t()]) :: :ok
  def main(args) do
    {:ok, supervisor} = Lemieux.Supervisor.start_link(name: RecallRuntime)

    try do
      measure(args)
      :ok
    after
      Supervisor.stop(supervisor)
    end
  end

  defp measure(["--capacity"]) do
    workspace([mode: "search"], fn baseline ->
      workspace([mode: "auto"], &capacity([baseline, &1]))
    end)
  end

  defp measure(args) do
    {opts, []} = OptionParser.parse!(args, strict: [local: :string, port: :integer])
    model = opts[:local] || "hashed"
    factory = factory(opts[:local], Keyword.get(opts, :port, 11_434))

    for project <- Corpus.projects("development"), mode <- ["search", "auto"] do
      workspace([mode: mode, model: model, factory: factory], &run(&1, project))
    end
  end

  defp workspace(opts, run) do
    tmp = Path.join(Containment.real_path(System.tmp_dir!()), "lmx-recall-" <> ID.generate())
    File.mkdir!(tmp)

    try do
      File.chmod!(tmp, 0o700)
      run.(Fixture.workspace(tmp, RecallRuntime, opts))
    after
      File.rm_rf!(tmp)
    end
  end

  defp run(c, project) do
    truth = Corpus.seed(c, project, true)
    {:ok, digest} = c.encoder.digest.()
    {:ok, count} = Index.reconcile(c.encoder)
    ^count = map_size(truth)

    samples =
      for [_, text, target] = q <- project.questions do
        {time, {rank, first}} = :timer.tc(fn -> ranking(c, text, target, truth) end)

        Map.merge(Evaluation.trial(c, project, truth, q), %{
          rank: rank,
          first: first,
          explicit_us: time
        })
      end

    summary = %{
      project: project.name,
      corpus: project.digest,
      mode: c.encoder.mode,
      model: c.encoder.model,
      digest: digest,
      delivery: Enum.frequencies_by(samples, & &1.delivery),
      proposal: Enum.frequencies_by(samples, & &1.proposal),
      top1: Enum.count(samples, &(&1.rank == 1)),
      top3: Enum.count(samples, &(&1.rank in 1..3)),
      related: Enum.count(samples, &(&1.rank == :related)),
      explicit_p50_us: percentile(samples, :explicit_us, 50),
      explicit_p95_us: percentile(samples, :explicit_us, 95),
      cases: samples
    }

    report(summary, samples)
  end

  defp ranking(c, text, target, truth) do
    {:ok, rows, nil} = Search.project(c.encoder, text, :interactive)
    sources = Enum.map(rows, &Corpus.source(&1, truth))
    {position(target, sources, truth), List.first(sources)}
  end

  defp position(target, sources, truth) when is_binary(target) do
    id = elem(Evaluation.identity(truth, target), 0)
    index = Enum.find_index(sources, &(&1 == id))
    index && index + 1
  end

  defp position(_, [], _), do: :empty
  defp position(_, _, _), do: :related

  # Use another session for each turn, with the same journal and index.
  # Timings from repetitions contribute no additional accuracy cases.
  defp capacity(contexts) do
    for c <- contexts do
      :ok = ProjectSearchFixtures.seed(c, 512, 128)
      {:ok, 640} = Index.reconcile(c.encoder)
    end

    for {path, text, expected} <- [
          {:words, "press exports", "Use quartz for press exports."},
          {:proposal, "printing color", nil},
          {:exact, "rule.1", "Use letter paper."},
          {:ambiguous, "internal setting", nil}
        ] do
      measure_pair(contexts, path, text, expected)
    end
  end

  defp measure_pair(contexts, path, text, expected) do
    samples =
      for i <- 1..20,
          c <- if(rem(i, 2) == 1, do: contexts, else: Enum.reverse(contexts)),
          do: {c.encoder.mode, capacity_turn(c, text, expected)}

    for {mode, rows} <- Enum.group_by(samples, &elem(&1, 0), &elem(&1, 1)) do
      report(%{path: path, mode: mode, records: 640, repetitions: length(rows)}, rows)
    end
  end

  defp capacity_turn(c, text, expected) do
    {s, {Scripted, agent} = p} = Fixture.start(c, [Scripted.complete("ok")])

    try do
      {blocks, receipt} = Fixture.ask(s, p, text)
      :ok = check_turn(blocks, receipt, expected)

      %{
        us: receipt["latency_us"],
        bytes: receipt["added_bytes"],
        outcome: receipt["outcome"],
        semantic: receipt["semantic"]
      }
    after
      GenServer.stop(s)
      Agent.stop(agent)
    end
  end

  defp check_turn([], %{"delivered" => false, "added_bytes" => 0}, nil), do: :ok

  defp check_turn([block], %{"delivered" => true, "added_bytes" => n}, expected)
       when n > 0 and is_binary(expected) do
    true = String.contains?(block, expected)
    :ok
  end

  defp report(metadata, samples) do
    result =
      Map.merge(metadata, %{
        reasons: Enum.frequencies_by(samples, & &1.outcome),
        semantic:
          samples |> Enum.map(& &1.semantic) |> Enum.reject(&is_nil/1) |> Enum.frequencies(),
        added_bytes: Enum.sum(Enum.map(samples, & &1.bytes)),
        p50_us: percentile(samples, :us, 50),
        p95_us: percentile(samples, :us, 95)
      })

    IO.puts(JSON.encode!(result))
  end

  defp factory(nil, _), do: &Evaluation.hashed/1

  defp factory(_, port) do
    fn model -> {Embeddings.local(model, port), fn -> Encoder.local_digest(model, port) end} end
  end

  defp percentile(rows, field, percent) do
    rows
    |> Enum.map(&Map.fetch!(&1, field))
    |> Enum.sort()
    |> Enum.at(ceil(length(rows) * percent / 100) - 1)
  end
end

MeasureMemoryRecall.main(System.argv())
