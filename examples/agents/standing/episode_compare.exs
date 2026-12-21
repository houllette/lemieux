Code.require_file("episode_queue.exs", __DIR__)

defmodule Standing.EpisodeCompare do
  @moduledoc """
  Two deliberately small, offline comparison policies. The queue belongs
  to the experiment. It is never installed in a session or a CLI command.
  The scripted providers know no questions, labels or answer aliases.
  """
  alias Lemieux.{Contract, Embeddings, Memory}
  alias Lemieux.Memory.Episodes
  alias Lemieux.RepositoryContext.Worker
  alias Standing.{EpisodeQueue, EpisodeReplay, EpisodeStore, EpisodeWork}

  @allowance %{time_ms: 10_000, tokens: 4096, cost_micros: 0}
  @limits %{calls: 160, time_ms: 1_600_000, tokens: 655_360, cost_micros: 0}

  @spec with_host(context :: map(), options :: keyword(), run :: (map() -> term())) :: term()
  def with_host(%{mode: mode} = c, opts, run) when mode in [:ranking, :extraction] do
    {:ok, tasks} = Task.Supervisor.start_link()

    {:ok, queue} =
      EpisodeQueue.start_link(
        tasks: tasks,
        concurrency: 2,
        waiting: 158,
        limits: @limits,
        meter: fn _, _ -> %{tokens: nil, cost_micros: 0} end
      )

    try do
      host = %{
        queue: queue,
        cache: EpisodeQueue.cache(queue),
        engine: engine(mode),
        enabled: opts[:background] != :offline,
        ranker: Keyword.get(opts, :ranker, &rank/2)
      }

      run.(Map.put(c, :host, host))
    after
      GenServer.stop(queue)
      Supervisor.stop(tasks)
    end
  end

  def with_host(c, _, run), do: run.(c)

  @spec batch(context :: map(), phase :: atom()) :: map()
  def batch(%{host: host} = c, phase) do
    # Cold includes preparing the entire comparison, including registered
    # query vectors. This is the optimistic case where all results are
    # ready. Neither pending nor missing results wait on the response path.
    before = EpisodeQueue.report(host.queue)
    grant = EpisodeStore.reader(c)
    ids = c.corpus.events |> Enum.map(& &1.key) |> Enum.uniq()
    questions = Enum.map(c.corpus.questions, & &1.text)
    {prepare_us, inputs} = :timer.tc(fn -> prepare(host, grant, ids, questions, phase) end)
    select = fn reader, filters -> select(host, inputs, reader, filters) end
    batch = EpisodeReplay.batch(Map.put(c, :candidate, select), phase)
    stats = statistics(host.queue, before, batch.cases)
    Map.put(batch, :background, Map.put(stats, :prepare_us, prepare_us))
  end

  def batch(c, phase), do: EpisodeReplay.batch(c, phase)

  defp prepare(host, grant, ids, questions, phase) do
    binding = Episodes.binding_digest(grant)
    path = elem(host.engine, 0)

    access = %{
      reader: fn -> {:ok, grant} end,
      consent: fn
        ^path, ^binding, _ -> :allow
        _, _, _ -> :deny
      end
    }

    # This host already knows the event IDs it committed. Fetch only
    # currently readable pins, including the surviving correction.
    documents =
      for id <- ids,
          {:ok, [pin]} <- [Episodes.search(grant, %{id: id})] do
        {:ok, job} = EpisodeWork.new(access, host.engine, {:document, pin})
        job
      end

    queries =
      for text <- questions, path == :ranking, into: %{} do
        {:ok, job} = EpisodeWork.new(access, host.engine, {:query, text})
        {Contract.sha256(text), job}
      end

    if host.enabled and phase == :cold do
      jobs = documents ++ Map.values(queries)

      for job <- jobs do
        {:ok, _} = EpisodeQueue.submit(host.queue, job, @allowance)
      end

      :ok = EpisodeQueue.drain(host.queue)
      %{calls: calls, reasons: reasons} = EpisodeQueue.report(host.queue)

      unless calls == length(jobs) and reasons == %{ok: calls},
        do: raise("unexpected background attempts")
    end

    %{binding: binding, documents: documents, queries: queries}
  end

  defp select(host, inputs, reader, filters) do
    # Host authorization precedes the bounded ranking callback. It
    # receives only the query and verified features, never the corpus.
    with true <- Episodes.binding_digest(reader) == inputs.binding,
         :allow <- reader.authorize.(:search, nil),
         true <- reader.ready.() do
      requested = Contract.sha256(filters.text)
      queries = Map.take(inputs.queries, [requested])

      if map_size(inputs.queries) == 0 or map_size(queries) == 1,
        do: choose(host.cache, %{inputs | queries: queries}, filters, host.ranker)
    else
      _ -> nil
    end
  end

  @spec choose(cache :: :ets.tid(), inputs :: map(), filters :: map(), ranker :: function()) ::
          map() | nil
  def choose(cache, inputs, filters, ranker) do
    work = fn ->
      with {:ok, query} <- query(cache, inputs.queries, filters.text),
           {:ok, rows} <- features(cache, inputs.documents, filters),
           %{automatic: pins, explicit: shortlist} = result <- ranker.(query, rows),
           true <- length(shortlist) <= 3 and length(pins) <= 1,
           true <- Enum.uniq(shortlist) == shortlist,
           available = Enum.map(rows, & &1.pin),
           true <- Enum.all?(shortlist ++ pins, &(&1 in available)) do
        result
      else
        _ -> nil
      end
    end

    case Worker.run(work, 150) do
      {:ok, %{} = result} -> result
      _ -> nil
    end
  end

  defp query(cache, queries, text) do
    terms = Enum.uniq(Memory.search_terms(text))

    case queries[Contract.sha256(text)] do
      nil when map_size(queries) == 0 ->
        {:ok, %{terms: terms, vector: nil}}

      nil ->
        :miss

      job ->
        with {:ok, vector} <- EpisodeQueue.lookup(cache, job),
             do: {:ok, %{terms: terms, vector: vector}}
    end
  end

  defp features(cache, jobs, filters) do
    Enum.reduce_while(jobs, {:ok, []}, fn job, {:ok, rows} ->
      {:document, pin} = job.target

      if eligible?(pin, filters) do
        case EpisodeQueue.features(cache, job) do
          {:ok, value, terms} -> {:cont, {:ok, [%{pin: pin, value: value, terms: terms} | rows]}}
          :miss -> {:halt, :miss}
        end
      else
        {:cont, {:ok, rows}}
      end
    end)
  end

  defp eligible?(pin, %{kind: kind, from: from, to: to}) do
    {:ok, at, _} = DateTime.from_iso8601(pin["occurred_at"])
    pin["event"] == to_string(kind) and DateTime.to_unix(at) in from..to//1
  end

  defp eligible?(_, _), do: true

  # No labels, fitted thresholds or vocabulary from either split. Keep
  # the lexical word coverage and the shipped automatic gap. Compare
  # cosine and a separate short list of extractive keyword stems.
  @spec rank(query :: map(), rows :: [map()]) :: map()
  def rank(query, rows) do
    scored =
      rows
      |> Enum.map(&{score(query, &1), &1.pin})
      |> Enum.filter(&(elem(&1, 0) > 0))
      |> Enum.sort_by(fn {score, pin} -> {-score, pin["episode_id"]} end)

    %{
      automatic: automatic(scored, length(query.terms)),
      explicit: scored |> Enum.take(3) |> Enum.map(&elem(&1, 1))
    }
  end

  defp automatic([{best, pin} | rest], n) when n >= 2 and best >= 2 / 3 do
    if rest == [] or best - elem(hd(rest), 0) >= 0.1, do: [pin], else: []
  end

  defp automatic(_, _), do: []

  defp score(%{terms: terms, vector: nil}, row) do
    roots = Enum.map(row.value, &prefix/1)
    Enum.count(terms, &(&1 in row.terms or prefix(&1) in roots)) / max(1, length(terms))
  end

  defp score(%{terms: terms, vector: vector}, row) do
    lexical = Enum.count(terms, &(&1 in row.terms)) / max(1, length(terms))
    cosine = dot(vector, row.value) / :math.sqrt(dot(vector, vector) * dot(row.value, row.value))
    if cosine >= 0.30, do: max(lexical, cosine), else: lexical
  end

  defp dot(a, b) when length(a) == length(b), do: Enum.zip_reduce(a, b, 0, &(&1 * &2 + &3))
  defp prefix(term), do: String.slice(term, 0, 4)

  defp engine(:ranking) do
    encoder =
      Embeddings.new("scripted-prefix-256-v1", fn _, texts ->
        {:ok, Enum.map(texts, &vector/1)}
      end)

    {:ranking, encoder}
  end

  defp engine(:extraction) do
    {:extraction, "scripted-keywords-v1",
     fn text ->
       terms =
         text
         |> Memory.search_terms()
         |> Enum.uniq()
         |> Enum.sort_by(&byte_size/1, :desc)
         |> Enum.take(4)

       {:ok, terms}
     end}
  end

  defp vector(text) do
    counts = Enum.frequencies_by(Memory.search_terms(text), &:erlang.phash2(prefix(&1), 256))
    for n <- 0..255, do: Map.get(counts, n, 0)
  end

  defp statistics(queue, before, rows) do
    report = EpisodeQueue.report(queue)
    delta = fn key -> report[key] - before[key] end
    events = Enum.take(report.samples, length(report.samples) - length(before.samples))

    reasons =
      for {reason, n} <- report.reasons,
          count = n - Map.get(before.reasons, reason, 0),
          count > 0,
          into: %{},
          do: {reason, count}

    reserved = Map.new(report.reserved, fn {key, n} -> {key, n - before.reserved[key]} end)

    stats = %{
      samples: events,
      reasons: reasons,
      reserved: reserved,
      cache_bytes: report.cache_bytes,
      calls: delta.(:calls),
      input_bytes: delta.(:input_bytes),
      spent_micros: delta.(:spent_micros),
      unknown_costs: delta.(:unknown_costs),
      observed_tokens: delta.(:observed_tokens),
      unknown_tokens: delta.(:unknown_tokens)
    }

    stats
    |> Map.delete(:samples)
    |> Map.merge(%{
      queue_us: percentiles(stats.samples, :lag_us),
      completion_us: percentiles(stats.samples, :elapsed_us),
      ranked_questions: Enum.count(rows, & &1[:ranked]),
      cost_usd: if(stats.unknown_costs == 0, do: stats.spent_micros / 1_000_000)
    })
  end

  defp percentiles(samples, key),
    do: Standing.EpisodeAudit.percentiles(Enum.map(samples, &Map.fetch!(&1, key)))
end
