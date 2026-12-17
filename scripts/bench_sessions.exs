# Run from the repository root with mix run --no-start scripts/bench_sessions.exs
# See "Running many sessions" in docs/embedding.md.
defmodule Lemieux.SessionBenchmark do
  @moduledoc false
  @behaviour Lemieux.Provider

  alias Lemieux.ProviderLimiter
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Store.Memory
  alias Lemieux.Supervisor, as: Runtime

  @defaults %{
    sessions: 128,
    turns: 4,
    fragments: 4,
    delay_ms: 0,
    provider_slots: 8,
    workload: "text",
    store: "memory",
    probe: "none"
  }
  @options [
    sessions: :integer,
    turns: :integer,
    fragments: :integer,
    delay_ms: :integer,
    provider_slots: :integer,
    workload: :string,
    store: :string,
    probe: :string
  ]

  # A provider recording each request would itself retain every prefix of
  # every transcript. This one only counts calls and emits fixed events.
  @impl true
  @spec run(
          state :: {map(), :counters.counters_ref()},
          request :: Lemieux.Request.t(),
          emit :: Lemieux.Provider.emit()
        ) :: :ok
  def run({config, calls}, request, emit) do
    :counters.add(calls, 1, 1)
    if config.delay_ms > 0, do: Process.sleep(config.delay_ms)

    if config.workload == "read" and List.last(request.entries).type == :user do
      call = %{id: Lemieux.ID.generate(), name: "read", arguments: %{"path" => "fixture.txt"}}
      emit.({:tool_call, call})
      emit.({:done, :tool_calls})
    else
      Enum.each(1..config.fragments, fn _ -> emit.({:text_delta, "test"}) end)
      emit.({:usage, %{input_tokens: 100, output_tokens: config.fragments}})
      emit.({:done, :stop})
    end

    :ok
  end

  @spec main(argv :: [String.t()]) :: :ok
  def main(argv) do
    config = options!(argv)
    Application.put_env(:req_llm, :load_dotenv, false, persistent: true)
    {:ok, _} = Application.ensure_all_started(:lemieux)
    dir = Path.join(System.tmp_dir!(), "lemieux-bench-" <> Lemieux.ID.generate())
    File.mkdir!(dir)

    try do
      File.write!(Path.join(dir, "fixture.txt"), String.duplicate("Lemieux fixture\n", 100))
      with_runtime(dir, config) |> JSON.encode!() |> IO.puts()
    after
      File.rm_rf!(dir)
    end
  end

  defp options!(argv) do
    {opts, extra} = OptionParser.parse!(argv, strict: @options)
    if extra != [], do: raise(ArgumentError, "expected only named options")
    config = Map.merge(@defaults, Map.new(opts))

    for key <- [:sessions, :turns, :fragments, :provider_slots], config[key] < 1 do
      raise ArgumentError, "#{key} must be positive"
    end

    if config.delay_ms < 0, do: raise(ArgumentError, "delay_ms must be non-negative")

    for {key, choices} <- [
          workload: ~w(text read),
          store: ~w(memory shared jsonl),
          probe: ~w(none queue idle)
        ],
        config[key] not in choices do
      raise ArgumentError, "#{key} must be one of #{Enum.join(choices, ", ")}"
    end

    config
  end

  defp with_runtime(dir, config) do
    {:ok, runtime} =
      Runtime.start_link(
        name: __MODULE__,
        provider_limiter: [max_concurrency: config.provider_slots]
      )

    calls = :counters.new(1, [:write_concurrency])

    opts = [
      supervisor: __MODULE__,
      provider: {__MODULE__, {config, calls}},
      provider_limit_key: :benchmark,
      cwd: dir,
      model: "bench:offline",
      context_window: 1_000_000
    ]

    try do
      warmup(config, opts)
      :counters.put(calls, 1, 0)
      :erlang.garbage_collect()
      baseline = :erlang.memory(:total)

      {start_us, {sessions, stores}} =
        :timer.tc(fn -> start(opts, config.sessions, config.store) end)

      try do
        benchmark(config, sessions, calls, baseline, start_us)
      after
        stop(sessions, stores)
      end
    after
      Supervisor.stop(runtime)
    end
  end

  defp warmup(config, opts) do
    {sessions, stores} = start(opts, 1, config.store)
    prompt(hd(sessions), config)
    stop(sessions, stores)
  end

  defp start(opts, n, kind) do
    stores =
      case kind do
        "jsonl" -> [JSONL.new(opts[:cwd])]
        "shared" -> [memory_store()]
        "memory" -> Enum.map(1..n, fn _ -> memory_store() end)
      end

    sessions =
      stores
      |> Stream.cycle()
      |> Stream.take(n)
      |> Enum.map(fn store ->
        {:ok, pid} = Lemieux.start_session([store: store] ++ opts)
        pid
      end)

    {sessions, stores}
  end

  defp memory_store do
    {:ok, store} = Memory.new(max_bytes: 256 * 1_024 * 1_024)
    store
  end

  defp stop(sessions, stores) do
    for pid <- sessions, do: GenServer.stop(pid)
    for {Memory, _} = store <- stores, do: :ok = Memory.close(store)
  end

  defp benchmark(config, sessions, calls, baseline, start_us) do
    fresh = memory(sessions)
    {initial, _} = :erlang.statistics(:exact_reductions)
    {gc, words, _} = :erlang.statistics(:garbage_collection)

    {elapsed, waves} =
      :timer.tc(fn ->
        Enum.map(1..config.turns, fn _ -> wave(sessions, config) end)
      end)

    {final, _} = :erlang.statistics(:exact_reductions)
    {gc_end, words_end, _} = :erlang.statistics(:garbage_collection)
    active = memory(sessions)
    total = :erlang.memory(:total) - baseline
    requests = :counters.get(calls, 1)
    samples = waves |> List.flatten() |> Enum.sort()
    prompts = length(samples)
    verify(config, prompts, requests)
    extra = probe(config.probe, sessions, config)
    for pid <- sessions, do: :erlang.garbage_collect(pid)

    %{
      config: config,
      otp: System.otp_release(),
      elixir: System.version(),
      schedulers: System.schedulers_online(),
      start_us: start_us,
      elapsed_us: elapsed,
      prompts: prompts,
      requests: requests,
      prompts_per_second: round(prompts * 1_000_000 / elapsed),
      p50_us: Enum.at(samples, div(prompts - 1, 2)),
      p95_us: Enum.at(samples, div(prompts * 95 - 1, 100)),
      reductions_per_prompt: div(final - initial, prompts),
      garbage_collections: gc_end - gc,
      reclaimed_words_per_prompt: div(words_end - words, prompts),
      fresh_session_bytes: fresh,
      active_session_bytes: active,
      collected_session_bytes: memory(sessions),
      vm_growth_bytes: total,
      extra: extra
    }
  end

  defp verify(config, prompts, requests) do
    expected = config.turns * config.sessions
    per_prompt = if config.workload == "read", do: 2, else: 1

    unless prompts == expected and requests == expected * per_prompt do
      raise "unexpected workload size (#{prompts} prompts, #{requests} requests)"
    end
  end

  defp wave(sessions, config) do
    sessions
    |> Task.async_stream(&prompt(&1, config),
      timeout: :infinity,
      max_concurrency: config.sessions,
      ordered: false
    )
    |> Enum.map(fn {:ok, us} -> us end)
  end

  defp prompt(session, config) do
    {us, {:ok, result}} = :timer.tc(fn -> Session.await(session, "Check this small fixture") end)
    expected = String.duplicate("test", config.fragments)
    %{text: ^expected, stop_reason: :stop, error: nil, entries: entries} = result

    if config.workload == "read" do
      [%{payload: %{"error" => false}}] = Enum.filter(entries, &(&1.type == :tool_result))
    end

    us
  end

  defp memory(pids) do
    bytes =
      Enum.reduce(pids, 0, fn pid, sum ->
        {:memory, bytes} = Process.info(pid, :memory)
        sum + bytes
      end)

    div(bytes, length(pids))
  end

  # Optional probes add a separately timed wave after the main sample.
  defp probe("none", _sessions, _config), do: nil

  defp probe("idle", sessions, config) do
    before = :erlang.memory(:total)
    Process.sleep(61_000)
    idle = memory(sessions)
    reclaimed = before - :erlang.memory(:total)
    {wake_us, _} = :timer.tc(fn -> wave(sessions, config) end)
    %{idle_session_bytes: idle, vm_reclaimed_bytes: reclaimed, wake_wave_us: wake_us}
  end

  defp probe("queue", sessions, config) do
    limiter = Runtime.provider_limiter(__MODULE__)

    leases =
      for _ <- 1..config.provider_slots do
        {:ok, lease} = ProviderLimiter.checkout(limiter, :benchmark, "holder", 1)
        lease
      end

    pending = Task.async(fn -> wave(sessions, config) end)

    waiting =
      try do
        wait_for_queue(limiter, config.sessions, System.monotonic_time(:millisecond) + 60_000)
        workers = Task.Supervisor.children(Runtime.task_supervisor(__MODULE__))
        true = length(workers) == config.sessions
        memory(workers)
      after
        Enum.each(leases, &ProviderLimiter.release/1)
      end

    {drain_us, _} = :timer.tc(fn -> Task.await(pending, :infinity) end)
    %{queued_worker_bytes: waiting, drain_us: drain_us}
  end

  defp wait_for_queue(limiter, n, deadline) do
    case ProviderLimiter.snapshot(limiter).buckets do
      %{benchmark: %{queued: ^n}} ->
        :ok

      _other ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: raise("provider queue did not fill")

        Process.sleep(2)
        wait_for_queue(limiter, n, deadline)
    end
  end
end

Lemieux.SessionBenchmark.main(System.argv())
