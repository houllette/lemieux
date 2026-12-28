# MIX_ENV=test mix run scripts/measure_memory_ranking.exs [--split holdout] [--local MODEL --port PORT]
# Pass --competition alone for the full 640-record controlled experiment.
defmodule MeasureMemoryRanking do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.{Index, Search, Vectors}
  alias Lemieux.Conversation.Command.AgentMemory
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.{Query, Semantic}
  alias LemieuxTest.MemoryBenchmark
  alias LemieuxTest.ProjectSearchFixtures, as: Fixture
  alias LemieuxTest.RankingFixtures, as: Corpus

  @spec main(args :: [String.t()]) :: :ok
  def main(args) do
    {opts, []} =
      OptionParser.parse!(args,
        strict: [local: :string, port: :integer, split: :string, competition: :boolean]
      )

    if opts[:competition] do
      [competition: true] = opts
      temporary(&competition/1)
    else
      split = Keyword.get(opts, :split, "development")
      projects = Corpus.projects(split)
      true = length(projects) == 2

      for project <- projects do
        report(%{project: project.name, split: split, corpus: project.digest})
        temporary(&measure(&1, project, [:words], opts))
        temporary(&measure(&1, project, [:aliases, :vectors, :interleave, :fusion], opts))
      end

      :ok
    end
  end

  defp temporary(run) do
    MemoryBenchmark.with_directory("ranking", fn dir ->
      run.(Fixture.setup_index(%{tmp_dir: dir}))
    end)
  end

  defp measure(c, project, methods, opts) do
    truth = Corpus.seed(c, project, methods != [:words])
    {encoder, calls} = MemoryBenchmark.encoder(c, opts, :ranking)

    for method <- methods do
      if method == :vectors, do: build(c.dir, encoder, calls)
      :counters.put(calls, 1, 0)
      :counters.put(calls, 3, 0)
      :counters.put(calls, 4, 0)

      samples =
        for question <- project.questions, do: sample(question, method, encoder, calls, truth)

      report(summary(samples, method, calls))
    end
  end

  defp sample([id, question, expected], method, encoder, calls, truth) do
    before = :counters.get(calls, 1)
    {time, {rows, outcome}} = :timer.tc(fn -> lookup(method, encoder, question) end)
    expected_calls = if method in [:words, :aliases] or id == "exact", do: 0, else: 1
    ^expected_calls = :counters.get(calls, 1) - before
    found = Enum.map(rows, &Corpus.source(&1, truth))

    %{
      id: id,
      us: time,
      outcome: outcome,
      duplicates: length(found -- Enum.uniq(found)),
      rank: rank(expected, truth, found),
      expected: expected,
      first: get_in(List.first(rows), ["key"])
    }
  end

  defp rank(nil, _, _), do: :unsupported

  defp rank(expected, truth, found) when is_list(expected) do
    if Enum.all?(expected, &(elem(Map.fetch!(truth, &1), 0) in found)),
      do: :conflict,
      else: :missing_side
  end

  defp rank(expected, truth, found) do
    id = elem(Map.fetch!(truth, expected), 0)
    Enum.find_index(found, &(&1 == id))
  end

  defp summary(samples, method, calls) do
    times = Enum.sort(Enum.map(samples, & &1.us))
    positives = Enum.filter(samples, &is_binary(&1.expected))

    by_source =
      positives
      |> Enum.group_by(fn s ->
        if String.starts_with?(s.expected, "@"), do: :history, else: :keys
      end)
      |> Map.new(fn {source, rows} -> {source, counts(rows)} end)

    %{
      method: method,
      hits: counts(positives),
      by_source: by_source,
      query_calls: :counters.get(calls, 1),
      query_bytes: :counters.get(calls, 3),
      digest_checks: :counters.get(calls, 4),
      positive_conflicts: for(s <- positives, s.outcome == :conflict, do: s.id),
      competing_pairs: Enum.count(samples, &(&1.rank == :conflict)),
      conflicts: Enum.count(samples, &(&1.rank == :conflict and &1.outcome == :conflict)),
      unsupported_with_candidates:
        Enum.count(samples, &(&1.rank == :unsupported and &1.first != nil)),
      duplicates: Enum.sum(Enum.map(samples, & &1.duplicates)),
      ms: for(p <- [0.50, 0.95], do: Enum.at(times, ceil(p * length(times)) - 1) / 1000),
      misses: for(s <- positives, s.rank not in 0..2, do: s.id),
      other_first: for(s <- positives, s.rank != 0, into: %{}, do: {s.id, s.first})
    }
  end

  defp counts(rows) do
    [Enum.count(rows, &(&1.rank == 0)), Enum.count(rows, &(&1.rank in 0..2)), length(rows)]
  end

  defp lookup(method, encoder, question) when method in [:words, :aliases] do
    action = {:agent_memory_search, "project", question}
    {:ok, json} = AgentMemory.manage({:project, encoder.policy.directory}, action, :json)
    {JSON.decode!(json), :explicit}
  end

  defp lookup(method, encoder, question) do
    Index.bounded(
      fn ->
        {:ok, request} = Search.request(encoder, question, :interactive)
        {:ok, query} = Query.new(request.filters, [], request.limit)

        case select(method, request, query) do
          :words ->
            lookup(:aliases, encoder, question)

          {:ok, picked} ->
            {:ok, rows, nil} = Search.fetch(request, picked)
            {rows, picked.outcome}
        end
      end,
      encoder.timeout_ms
    )
  end

  defp select(:fusion, r, q), do: Search.select(r, q)

  defp select(method, r, q) do
    with {:ok, rows, guard} <- Search.pool(r, q) do
      pins = control(method, rows, q.limit)
      {:ok, Map.merge(guard, %{pins: pins, outcome: :explicit})}
    end
  end

  defp control(:vectors, rows, limit) do
    rows
    |> Enum.filter(&(&1.semantic >= 0.30))
    |> Enum.sort_by(&{-&1.semantic, &1.tie})
    |> Enum.take(limit)
    |> Enum.map(& &1.pin)
  end

  # Reproduce #333's two separate rankings and alternating merge order
  # without keeping an obsolete ranker on the production search path.
  defp control(:interleave, rows, limit) do
    {history, keys} = Enum.split_with(rows, &(&1.pin["kind"] == "episode"))

    keys =
      keys
      |> Enum.filter(&(&1.lexical > 0 or &1.semantic >= 0.30))
      |> Enum.sort_by(&{-(&1.lexical + &1.semantic), &1.pin["key"]})
      |> Enum.take(limit)
      |> Enum.map(& &1.pin)

    words =
      history
      |> Enum.filter(&(&1.lexical > 0))
      |> Enum.sort_by(&{-&1.lexical, &1.tie})
      |> Enum.take(limit)
      |> Enum.map(& &1.pin)

    {:ok, pins} = Semantic.merge(words, control(:vectors, history, limit), limit)
    {:ok, combined} = Semantic.merge(keys, pins, limit)
    combined
  end

  defp build(directory, encoder, calls) do
    {:ok, digest} = encoder.digest.()
    {time, {:ok, count}} = :timer.tc(fn -> Index.reconcile(encoder) end)

    report(%{
      model: encoder.model,
      digest: digest,
      build_ms: time / 1000,
      records: count,
      bytes: File.stat!(Vectors.path(directory)).size,
      batches: :counters.get(calls, 2),
      document_bytes: :counters.get(calls, 3)
    })
  end

  defp competition(c) do
    {encoder, probes} = Corpus.competition(c)
    {:ok, 640} = Index.reconcile(encoder)

    search = fn q ->
      {:ok, rows, nil} = Search.project(encoder, q, :operator)
      rows
    end

    ranks =
      for {query, expected} <- probes, into: %{} do
        i = Enum.find_index(search.(query), &(&1["key"] == expected))
        {expected, i && i + 1}
      end

    {:ok, old} = Storage.recall({:project, c.dir}, "rule.1")
    {:ok, _} = Storage.set({:project, c.dir}, "rule.1", "Now use A4.", old["entry_id"])
    {:ok, [pin]} = Episodes.search(c.grant, %{id: "item-1"})
    :ok = Episodes.forget(c.grant, pin["episode_revision"])
    {:ok, 639} = Index.reconcile(encoder)
    {:ok, index} = Vectors.read(c.dir)

    check = fn ->
      Enum.map(
        ["paraphrasea", "paraphrasel", "paraphrasec", "rule.1", "quartz", "letter"],
        search
      )
    end

    results = check.()

    false =
      Enum.any?(
        List.flatten(results),
        &(&1["key"] == "@item-1" or &1["excerpt"] == "Use letter paper.")
      )

    [%{"key" => "rule.1", "excerpt" => "Now use A4."} | _] = Enum.at(results, 3)
    :ok = Vectors.clear(c.dir)
    {:ok, 639} = Index.reconcile(encoder)
    {:ok, ^index} = Vectors.read(c.dir)
    ^results = check.()
    report(%{rank: ranks, identical_after_rebuild: true})
    true = Enum.all?(ranks, fn {_, rank} -> rank == 1 end)
    :ok
  end

  defp report(row), do: IO.puts(JSON.encode!(row))
end

MeasureMemoryRanking.main(System.argv())
