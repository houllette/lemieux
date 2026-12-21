# MIX_ENV=test mix run scripts/measure_project_search.exs [--local MODEL --port 11434]
# Uses synthetic decisions, a fresh private directory and no chat provider.
defmodule MeasureProjectSearch do
  @moduledoc false
  alias Lemieux.CLI.{Config, ProjectMemory}
  alias Lemieux.CLI.ProjectMemory.{Encoder, Index, Search, Vectors}
  alias Lemieux.{Contract, Embeddings, ID, Memory}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.Workspace.Containment
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.{Query, Semantic}
  alias LemieuxTest.ProjectSearchFixtures, as: Fixture

  @question "printing color"

  @spec main(args :: [String.t()]) :: :ok
  def main(args) do
    {opts, []} =
      OptionParser.parse!(args, strict: [local: :string, port: :integer, samples: :integer])

    samples = Keyword.get(opts, :samples, 20)
    true = samples in 1..100
    tmp = Path.join(Containment.real_path(System.tmp_dir!()), "lmx-search-" <> ID.generate())
    File.mkdir!(tmp)

    try do
      File.chmod!(tmp, 0o700)
      c = Fixture.setup_index(%{tmp_dir: tmp})
      :ok = Fixture.seed(c, 512, 128)
      {encoder, counters} = encoder(c, opts)
      run(c, encoder, counters, samples)
    after
      File.rm_rf!(tmp)
    end
  end

  defp encoder(c, opts) do
    port = Keyword.get(opts, :port, 11_434)
    model = opts[:local] || "fixture:local"
    :ok = Config.update(c.config.path, &put_in(&1, ["memory_search", "model"], model))
    {:ok, config} = Config.load(c.config.path)
    counters = :counters.new(4, [])

    factory = fn name ->
      {base, digest} =
        if opts[:local] do
          {Embeddings.local(name, port), fn -> Encoder.local_digest(name, port) end}
        else
          {Embeddings.new("scripted", fn _, texts -> {:ok, Enum.map(texts, &Fixture.vector/1)} end),
           fn -> {:ok, Contract.sha256("fixture")} end}
        end

      metered =
        Embeddings.new(base.id, fn role, texts ->
          :counters.add(counters, if(role == :query, do: 1, else: 2), 1)
          if role == :document, do: :counters.add(counters, 3, length(texts))
          base.encode.(role, texts)
        end)

      {metered,
       fn ->
         :counters.add(counters, 4, 1)
         digest.()
       end}
    end

    {Encoder.resolve(config, [], c.policy, memory_encoder: factory), counters}
  end

  defp run(c, encoder, counters, samples) do
    {:ok, digest} = encoder.digest.()

    report(%{
      model: encoder.model,
      digest: digest,
      samples: samples,
      otp: System.otp_release(),
      elixir: System.version(),
      schedulers: System.schedulers_online()
    })

    build("cold", encoder, counters)
    build("restart", encoder, counters)

    for method <- [:words, :request, :index] do
      sample(method, encoder, @question)
      reset(counters)
      {times, bytes} = peak(fn -> for _ <- 1..samples, do: sample(method, encoder, @question) end)

      report(%{
        method: method,
        select_ms: percentiles(times, :select),
        verify_ms: percentiles(times, :verify),
        total_ms: percentiles(times, :total),
        peak_delta_bytes: bytes,
        calls: counts(counters),
        oldest_top3: Enum.count(times, &("@item-1" in Enum.take(&1.matches, 3)))
      })
    end

    for text <- ["quartz", @question, "sheet dimensions", "Which sheet dimensions should we use?"] do
      methods = Map.new([:words, :request, :index], &{&1, sample(&1, encoder, text).matches})
      report(Map.put(methods, :query, text))
    end

    {:ok, current} = Storage.recall({:project, c.dir}, "rule.1")
    {:ok, _} = Storage.set({:project, c.dir}, "rule.1", "Use A4 paper.", current["entry_id"])
    build("one_change", encoder, counters)
    {:ok, [pin]} = Episodes.search(c.grant, %{id: "item-1"})
    :ok = Episodes.forget(c.grant, pin["episode_revision"])
    {:ok, [], :indexing} = Search.project(encoder, @question, :interactive)
    build("withdrawal", encoder, counters)
    {:ok, rows, nil} = Search.project(encoder, @question, :interactive)
    false = Enum.any?(rows, &(&1["key"] == "@item-1"))
    report(%{withdrawn: true})
  end

  defp build(name, encoder, counters) do
    reset(counters)
    {{time, {:ok, count}}, bytes} = peak(fn -> :timer.tc(fn -> Index.reconcile(encoder) end) end)
    file = Vectors.path(encoder.policy.directory)

    report(%{
      build: name,
      records: count,
      ms: time / 1000,
      calls: counts(counters),
      storage_bytes: File.stat!(file).size,
      peak_delta_bytes: bytes
    })
  end

  defp sample(method, encoder, question) do
    Index.bounded(
      fn ->
        {:ok, request} = Search.request(encoder, question, :interactive)
        request = grants(method, request)
        {select, picked} = :timer.tc(fn -> select(method, request) end)
        {verify, rows} = :timer.tc(fn -> verify(method, request, picked) end)

        %{
          select: select,
          verify: verify,
          total: select + verify,
          matches: Enum.map(rows, & &1["key"])
        }
      end,
      30_000
    )
  end

  # Match the operator command's existing key reader on the two baselines.
  defp grants(:index, request), do: request

  defp grants(_, request) do
    target = {:project, request.encoder.policy.directory}
    %{request | memory: Memory.local(target, "project", :read_only)}
  end

  defp select(:index, r) do
    {:ok, query} = Query.new(r.filters, [], r.limit)
    {:ok, picked} = Search.select(r, query)
    picked
  end

  defp select(method, r) do
    encoder = if method == :request, do: r.encoder.embedder
    opts = [embedder: encoder, timeout_ms: 10_000, limit: 8]
    {:ok, pins} = Episodes.search(r.history, r.filters, opts)

    {:ok, keys} =
      Memory.Search.select(r.memory, r.filters.text, [min_score: 0.30] ++ opts, :explicit)

    {pins, keys}
  end

  defp verify(:index, request, picked) do
    {:ok, rows, nil} = Search.fetch(request, picked)
    rows
  end

  defp verify(_, r, {pins, keys}) do
    {:ok, history} = if pins == [], do: {:ok, []}, else: Episodes.fetch(r.history, pins)
    if keys != [], do: {:ok, ^keys} = Memory.recall(r.memory, Enum.map(keys, & &1["key"]))
    {:ok, rows} = Semantic.merge(keys, Enum.map(history, &ProjectMemory.reference/1), 8)
    rows
  end

  # Approximate transient BEAM allocation, not an RSS or model memory
  # measurement. Include ref-counted binaries and all VM processes.
  defp peak(work) do
    baseline = memory()
    watcher = Task.async(fn -> observe(baseline) end)
    result = work.()
    send(watcher.pid, :done)
    {result, Task.await(watcher) - baseline}
  end

  defp observe(peak) do
    receive do
      :done -> max(peak, memory())
    after
      10 -> observe(max(peak, memory()))
    end
  end

  defp memory, do: :erlang.memory(:processes_used) + :erlang.memory(:binary)

  defp percentiles(times, field) do
    sorted = Enum.sort(Enum.map(times, &Map.fetch!(&1, field)))
    for fraction <- [0.50, 0.95], do: Enum.at(sorted, ceil(length(times) * fraction) - 1) / 1000
  end

  defp reset(counters), do: for(i <- 1..4, do: :counters.put(counters, i, 0))
  defp counts(counters), do: for(i <- 1..4, do: :counters.get(counters, i))
  defp report(metrics), do: IO.puts(JSON.encode!(metrics))
end

MeasureProjectSearch.main(System.argv())
