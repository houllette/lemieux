defmodule LemieuxTest.MemoryQualification.Timing do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Automatic, Index, Ranking, Search, Snapshot, Store, Vectors}
  alias Lemieux.{Embeddings, Hooks}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.AgentMemory.Storage.Project
  alias Lemieux.Extensions.Continuity.Delivery
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.MemoryQualification, as: Trial
  alias LemieuxTest.{ProjectSearchFixtures, RecallEvaluation}
  alias LemieuxTest.RecallFixtures, as: Fixture

  @queries [
    {"proposal", "printing color"},
    {"exact", "rule.1"},
    {"supported", "press exports"},
    {"ambiguous", "internal setting"}
  ]
  @extra {"detail", "Which command validates signed receipts?"}
  @identity ~w(entry_id revision source_revision episode_revision excerpt)

  # Keep the original four paths and record set intact. Then replace one
  # distractor with a supported paraphrase and time the actual expansion.
  # A failed build produces no warm pairs. Never credit a fallback.
  @spec paired(words :: map(), configured :: map(), calls :: term(), plan :: map()) :: map()
  def paired(words, configured, calls, plan) do
    [history, keys] = plan.journal
    contexts = for c <- [words, configured], do: seed(c, history, keys)
    experiment = %{contexts: contexts, calls: calls, samples: plan.samples}
    cold = measure(experiment, @queries)
    build = build(configured, calls)

    report = %{history: history, keys: keys, cold: cold, build: build, warm: %{}, profiles: %{}}

    if build.indexed == history + keys do
      warm = measure(experiment, @queries)
      probes = profile(List.last(contexts), calls, hd(@queries), plan.traces)
      report = %{report | warm: warm, profiles: %{"proposal" => probes}}
      if plan.detail, do: detail(report, experiment, plan.traces), else: report
    else
      report
    end
  end

  defp seed(c, history, keys) do
    :ok = ProjectSearchFixtures.seed(c, history, keys)
    {:ok, exact} = Storage.recall({:project, c.dir}, "rule.1")
    {:ok, [source]} = ProjectMemory.search(c.dir, "press exports")
    Map.put(c, :expected, %{"exact" => exact, "supported" => source})
  end

  defp detail(report, experiment, samples) do
    contexts =
      for c <- experiment.contexts do
        target = {:project, c.dir}
        {:ok, row} = Storage.recall(target, "rule.2")

        {:ok, update} =
          Storage.set(
            target,
            "rule.2",
            "Run bin/audit to verify signed receipts.",
            row["entry_id"]
          )

        put_in(c, [:expected, "detail"], update)
      end

    configured = List.last(contexts)
    calls = experiment.calls
    update = build(configured, calls)
    result = Map.put(report, :update, update)

    if update.indexed == report.history + report.keys do
      detail = measure(%{experiment | contexts: contexts}, [@extra])
      trace = profile(configured, calls, @extra, samples)

      %{
        result
        | warm: Map.merge(report.warm, detail),
          profiles: Map.put(report.profiles, "detail", trace)
      }
    else
      result
    end
  end

  defp build(c, calls) do
    start = Trial.counts(calls)
    {cpu, _} = :erlang.statistics(:runtime)
    {{us, result}, stages} = trace(fn -> :timer.tc(fn -> Index.reconcile(c.encoder) end) end)
    {stop, _} = :erlang.statistics(:runtime)
    file = Vectors.path(c.dir)
    bytes = if File.regular?(file), do: File.stat!(file).size, else: 0

    status =
      case result do
        {:ok, n} -> %{indexed: n, error: nil}
        {:error, reason} when is_atom(reason) -> %{indexed: 0, error: reason}
        _ -> %{indexed: 0, error: :unavailable}
      end

    Map.merge(status, %{
      calls: Trial.delta(calls, start),
      us: us,
      storage_bytes: bytes,
      cpu_ms: stop - cpu,
      stages: stages
    })
  end

  # Alternate which member of the pair goes first. The encoder is never
  # invoked during the word control. The raw order in the file is fixed.
  defp measure(experiment, queries) do
    Map.new(queries, fn {path, _} = query ->
      before = Trial.counts(experiment.calls)
      {cpu, _} = :erlang.statistics(:runtime)

      pairs =
        for i <- 1..experiment.samples do
          experiment.contexts |> order(i) |> Enum.map(&turn(&1, query)) |> order(i)
        end

      {stop, _} = :erlang.statistics(:runtime)
      {path, %{cpu_ms: stop - cpu, calls: Trial.delta(experiment.calls, before), pairs: pairs}}
    end)
  end

  defp order(pair, i) when rem(i, 2) == 0, do: Enum.reverse(pair)
  defp order(pair, _), do: pair

  defp turn(c, {path, question}) do
    {session, {Scripted, agent} = p} = Fixture.start(c, [Scripted.complete("ok")])

    try do
      {wall, {blocks, receipt}} = :timer.tc(fn -> Fixture.ask(session, p, question) end)
      [request] = Scripted.requests(p)
      true = receipt["request_id"] == request.context.request_id
      :ok = RecallEvaluation.verify_explanation(session, receipt)
      payloads = for e <- request.entries, e.payload["source"] == "source_memory", do: e.payload
      :ok = verify(payloads, blocks, receipt, c.expected[path])

      [
        receipt["latency_us"],
        wall,
        receipt["added_bytes"],
        receipt["outcome"],
        receipt["support"],
        receipt["semantic"]
      ]
    after
      GenServer.stop(session)
      Agent.stop(agent)
    end
  end

  defp verify([], [], %{"delivered" => false, "sources" => [], "added_bytes" => 0}, _), do: :ok

  defp verify(
         [payload],
         [text],
         %{"delivered" => true, "sources" => [source], "added_bytes" => bytes},
         expected
       )
       when is_map(expected) do
    ^bytes = byte_size(JSON.encode!(%{"type" => "user", "payload" => payload})) + 1
    [_, data] = String.split(text, "\n", parts: 2)
    [row] = JSON.decode!(data)
    ^source = Map.take(row, Map.keys(source))
    reference = Map.take(expected, @identity)
    ^reference = Map.take(row, Map.keys(reference))
    :ok
  end

  # Call-time counters alone expose no values, even when a worker is
  # cancelled. Keep the extra diagnostic turns out of the paired samples.
  # A scheduler's active time is different from elapsed HTTP time, which
  # the instrumented encoder measures independently in the same runs.
  @stages [
    journal: {Store, :snapshot, 2},
    inventory: {Project, :all_slots, 1},
    probe: {Automatic, :measure, 3},
    candidates: {Snapshot, :from_read, 4},
    vectors: {Vectors, :read, 1},
    metadata: {Index, :checked_digest, 2},
    grants: {Search, :permitted, 3},
    permissions: {Hooks, :before_tool_call, 3},
    guard: {Snapshot, :check, 1},
    embedding: {Embeddings, :embed, 3},
    scoring: {Search, :scored, 4},
    ranking: {Ranking, :rank, 2},
    publication: {Vectors, :write, 2},
    dispatch: {Delivery, :confirm, 3}
  ]

  defp profile(c, calls, query, count) do
    before = Trial.counts(calls)
    {turns, stages} = trace(fn -> for _ <- 1..count//1, do: turn(c, query) end)
    %{turns: turns, stages: stages, calls: Trial.delta(calls, before)}
  end

  defp trace(work) do
    session = :trace.session_create(:memory_costs, self(), [])

    try do
      for {_, {mod, _, _} = mfa} <- @stages do
        Code.ensure_loaded!(mod)
        1 = :trace.function(session, mfa, true, [:call_time])
      end

      :trace.process(session, :all, true, [:call, :arity])
      result = work.()
      stats = Map.new(@stages, fn {label, mfa} -> {label, costs(session, mfa)} end)
      {result, stats}
    after
      :trace.session_destroy(session)
    end
  end

  defp costs(session, mfa) do
    {:call_time, rows} = :trace.info(session, mfa, :call_time)

    Enum.reduce(rows, [0, 0], fn {_, count, seconds, us}, [n, total] ->
      [n + count, total + seconds * 1_000_000 + us]
    end)
  end
end
