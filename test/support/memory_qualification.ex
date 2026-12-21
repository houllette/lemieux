defmodule LemieuxTest.MemoryQualification do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.{Index, Ranking, Search, Vectors}
  alias Lemieux.Conversation.Command.AgentMemory
  alias Lemieux.Embeddings
  alias Lemieux.Memory.Episodes.Query
  alias LemieuxTest.RankingFixtures, as: Corpus
  alias LemieuxTest.RecallEvaluation

  @counters [
    :documents,
    :queries,
    :metadata,
    :document_bytes,
    :query_bytes,
    :document_us,
    :query_us,
    :metadata_us,
    :encoded_documents,
    :encoded_queries
  ]

  @spec instrument(arm :: String.t(), factory :: function()) ::
          {keyword(), :counters.counters_ref()}
  def instrument(arm, factory) do
    calls = :counters.new(length(@counters), [])

    mode = if arm in ["words", "aliases"], do: "off", else: "auto"
    metered = fn model -> instrumented(factory.(model), calls) end
    {[mode: mode, model: arm, factory: metered], calls}
  end

  defp instrumented({base, digest}, calls) do
    embedder =
      Embeddings.new(base.id, fn role, texts ->
        n = if role == :query, do: 2, else: 1
        :counters.add(calls, n, 1)
        :counters.add(calls, n + 3, :erlang.iolist_size(texts))
        {us, result} = :timer.tc(fn -> base.encode.(role, texts) end)
        :counters.add(calls, n + 5, us)

        if match?({:ok, vectors} when length(vectors) == length(texts), result),
          do: :counters.add(calls, n + 8, length(texts))

        result
      end)

    {embedder,
     fn ->
       :counters.add(calls, 3, 1)
       {us, result} = :timer.tc(digest)
       :counters.add(calls, 8, us)
       result
     end}
  end

  @spec counts(calls :: term()) :: map()
  def counts(calls) do
    Map.new(Enum.with_index(@counters, 1), fn {name, slot} ->
      {name, :counters.get(calls, slot)}
    end)
  end

  @spec delta(calls :: term(), before :: map()) :: map()
  def delta(calls, before), do: Map.merge(before, counts(calls), fn _, a, b -> b - a end)

  @spec build(context :: map(), calls :: term()) :: map()
  def build(c, calls) do
    start = counts(calls)
    {cpu, _} = :erlang.statistics(:runtime)
    {us, {rows, bytes}} = :timer.tc(fn -> prepare(c.encoder) end)
    {stop, _} = :erlang.statistics(:runtime)

    Map.merge(delta(calls, start), %{
      us: us,
      cpu_ms: stop - cpu,
      indexed: rows,
      storage_bytes: bytes
    })
  end

  defp prepare(nil), do: {0, 0}

  defp prepare(encoder) do
    {:ok, count} = Index.reconcile(encoder)
    {count, File.stat!(Vectors.path(encoder.policy.directory)).size}
  end

  # Each project is seeded once per policy. Query the genuine project command
  # and the passive path separately. A prompt starts with an empty transcript.
  @spec run(context :: map(), project :: map(), arm :: String.t(), calls :: term()) :: map()
  def run(c, project, arm, calls) do
    truth = Corpus.seed(c, project, arm != "words")
    build = build(c, calls)
    start = counts(calls)
    {cpu, _} = :erlang.statistics(:runtime)

    ranks = Enum.map(project.questions, &explicit(c, &1, truth))
    searches = delta(calls, start)
    middle = counts(calls)
    {split, _} = :erlang.statistics(:runtime)

    cases =
      Enum.zip_with(project.questions, ranks, fn q, rank ->
        trial = RecallEvaluation.trial(c, project, truth, q)
        Map.merge(rank, verified(trial, project, truth, List.last(q)))
      end)

    {stop, _} = :erlang.statistics(:runtime)
    passive = Map.put(delta(calls, middle), :cpu_ms, stop - split)
    prior = counts(calls)
    audited = Enum.zip_with(project.questions, cases, &audit(c, &1, &2, truth))
    {done, _} = :erlang.statistics(:runtime)

    %{
      project: project.name,
      corpus: project.digest,
      arm: arm,
      build: build,
      cases: audited,
      searches: Map.put(searches, :cpu_ms, split - cpu),
      passive: passive,
      audit: Map.put(delta(calls, prior), :cpu_ms, done - stop)
    }
  end

  # Audit only proposals the passive path actually produced in time. Reopen
  # the same frozen project after *all* turns, re-rank it independently, and
  # require a match by revision. Keep this extra work out of passive timings.
  defp audit(_, _, %{proposed: nil} = row, _), do: Map.put(row, :signal, nil)

  defp audit(c, [_, text, _], row, truth) do
    {:ok, r} = Search.request(c.encoder, text, :interactive)
    {:ok, q} = Query.new(r.filters, [], r.limit)
    {:ok, pool, guard} = Search.pool(r, q)
    :ok = guard.check.()
    signal = signal(pool, q.limit, RecallEvaluation.identity(truth, row.proposed))
    Map.put(row, :signal, signal)
  end

  defp signal(pool, limit, identity) do
    with %{outcome: :ranked, pins: [pin | _]} <- Ranking.rank(pool, limit),
         ^identity <- {pin["entry_id"], pin["source_revision"] || pin["revision"]} do
      best = Enum.find(pool, &(&1.pin == pin))

      other =
        pool
        |> Enum.reject(&(&1.source == best.source))
        |> Enum.map(& &1.semantic)
        |> Enum.max(fn -> 0.0 end)

      Enum.map([best.semantic, best.semantic - other, best.lexical], &round(&1 * 10_000))
    else
      _ -> nil
    end
  end

  defp explicit(c, [id, text, target], truth) do
    {us, {:ok, rows, fallback}} = :timer.tc(fn -> lookup(c, text) end)
    results = Enum.map(rows, &Corpus.source(&1, truth))
    rank = if is_binary(target), do: position(truth, target, results)
    first = get_in(List.first(rows), ["key"])

    %{
      id: id,
      target: target,
      first: first,
      rank: rank,
      search_us: us,
      fallback: fallback,
      duplicate_hits: length(results -- Enum.uniq(results))
    }
  end

  defp lookup(%{encoder: nil} = c, text) do
    action = {:agent_memory_search, "project", text}
    {:ok, json} = AgentMemory.manage({:project, c.dir}, action, :json)
    {:ok, JSON.decode!(json), nil}
  end

  defp lookup(c, text), do: Search.project(c.encoder, text, :interactive)

  defp position(truth, target, results) do
    {id, _, _} = Map.fetch!(truth, target)
    index = Enum.find_index(results, &(&1 == id))
    index && index + 1
  end

  defp verified(trial, project, truth, target) do
    result = %{
      target: target,
      delivered: key(project, truth, get_in(trial.receipt, ["entry_id"])),
      proposed: key(project, truth, trial.proposed_entry),
      delivery: trial.delivery,
      outcome: trial.outcome,
      support: trial.support,
      citation: trial.receipt,
      semantic: trial.semantic,
      bytes: trial.bytes,
      passive_us: trial.us
    }

    true = score(result, :delivered) == trial.delivery
    true = is_nil(result.delivered) or is_nil(result.proposed)
    Map.put(result, :candidate, score(result, :candidate))
  end

  defp key(_, _, nil), do: nil

  defp key(project, truth, id) do
    [key | _] = Enum.find(project.records, fn [key | _] -> match?({^id, _, _}, truth[key]) end)
    key
  end

  # The second score is a counterfactual upper bound on the number of
  # insertions. No unqualified proposal ever becomes a provider entry.
  @spec score(row :: map(), policy :: :delivered | :candidate) :: atom()
  def score(row, policy) do
    actual = row.delivered || if(policy == :candidate, do: row.proposed)
    expected = if is_binary(row.target), do: row.target

    cond do
      is_nil(actual) and is_nil(expected) -> :abstain
      is_nil(actual) -> :miss
      actual == expected -> :correct
      true -> :wrong
    end
  end

  # Keep the raw rows auditable without writing requests, vector values,
  # absolute file names or another copy of all questions to the report.
  @original ~w(id rank first delivered proposed outcome semantic bytes passive_us search_us fallback duplicate_hits signal)a
  @fields @original ++ [:support, :citation]

  @spec pack(result :: map()) :: map()
  def pack(result) do
    rows = Enum.map(result.cases, fn row -> Enum.map(@fields, &Map.fetch!(row, &1)) end)
    Map.merge(result, %{fields: @fields, cases: rows})
  end

  @spec unpack(result :: map(), project :: map()) :: [map()]
  def unpack(result, project) do
    true = project.digest == result["corpus"]
    # Read the original M18 archive without rewriting historical data.
    keys = if length(result["fields"]) == length(@original), do: @original, else: @fields
    true = Enum.map(keys, &Atom.to_string/1) == result["fields"]
    true = length(project.questions) == length(result["cases"])

    Enum.zip_with(project.questions, result["cases"], fn [id, _, target], fields ->
      true = length(fields) == length(keys)
      %{id: ^id} = row = Map.new(Enum.zip(keys, fields))
      row = Map.put(row, :target, target)
      Map.merge(row, %{delivery: score(row, :delivered), candidate: score(row, :candidate)})
    end)
  end

  @spec screen(row :: map(), gate :: map()) :: String.t() | nil
  def screen(%{delivered: source}, _) when is_binary(source), do: source

  def screen(%{signal: [cosine, margin, lexical]} = row, gate) do
    if cosine >= gate["cosine"] and margin >= gate["margin"] and lexical >= gate["lexical"],
      do: row.proposed
  end

  def screen(_, _), do: nil
end
