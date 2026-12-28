for file <- ~w(episode_corpus episode_audit episode_store episode_replay episode_compare) do
  Code.require_file(file <> ".exs", __DIR__)
end

defmodule Standing.EpisodeReport do
  @moduledoc """
  Offline comparison. All histories, approvals and provider replies are
  synthetic. Counting a hit requires a verified dispatch of the correct
  entry. A top-three match alone does not earn automatic recall credit.
  """
  alias Standing.{EpisodeCompare, EpisodeCorpus, EpisodeReplay, EpisodeStore}
  import Standing.EpisodeAudit, only: [percentiles: 1]

  @spec main(args :: [String.t()]) :: :ok
  def main(args) do
    {opts, []} =
      OptionParser.parse!(args, strict: [output: :string, compact: :boolean, compare: :boolean])

    command("episode-report-", opts, &run/2)
  end

  @doc "Build and emit one offline report using a private, temporary workspace."
  @spec command(prefix :: String.t(), opts :: keyword(), build :: (Path.t(), keyword() -> map())) ::
          :ok
  def command(prefix, opts, build) do
    dir = Lemieux.Extensions.Workspace.Containment.real_path(System.tmp_dir!())
    root = Path.join(dir, prefix <> Lemieux.ID.generate())
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    # The command owns this VM. A scripted timeout exercises backoff
    # once per batch and its warning would corrupt JSON on stdout.
    previous_level = Logger.level()
    Logger.configure(level: :error)

    try do
      report = build.(root, opts)
      json = if opts[:compact], do: compact(report), else: JSON.encode!(report) <> "\n"
      if path = opts[:output], do: File.write!(path, json), else: IO.write(json)
    after
      Logger.configure(level: previous_level)
      File.rm_rf!(root)
    end
  end

  # Keep the published file diffable, with one line per measured batch.
  # The default output also retains dispatch-level detail for local audits.
  @spec compact(report :: map()) :: iodata()
  def compact(report) do
    header = JSON.encode!(Map.delete(report, :runs))
    runs = Enum.map_join(report.runs, ",\n", &JSON.encode!(Map.delete(&1, :outcomes)))
    [binary_part(header, 0, byte_size(header) - 1), ",\"runs\":[\n", runs, "\n]}\n"]
  end

  @spec run(root :: Path.t(), options :: keyword()) :: map()
  def run(root, opts \\ []) do
    {:ok, supervisor} = Lemieux.Supervisor.start_link(name: __MODULE__)

    try do
      sizes = Keyword.get(opts, :sizes, [12, 48, 120])
      splits = Keyword.get(opts, :splits, [:development, :validation])
      candidates = if opts[:compare], do: [:ranking, :extraction], else: []
      modes = Keyword.get(opts, :modes, [:off, :agent, :session, :episodes] ++ candidates)

      groups =
        for split <- splits, size <- sizes, mode <- modes do
          corpus = EpisodeCorpus.build(split, size)
          dir = Path.join(root, "#{split}-#{size}-#{mode}")
          File.mkdir!(dir)
          measure(dir, corpus, mode, opts)
        end

      %{version: 1, seed: 315, environment: environment(), runs: List.flatten(groups)}
    after
      Supervisor.stop(supervisor)
    end
  end

  defp environment do
    %{
      elixir: System.version(),
      otp: System.otp_release(),
      os: inspect(:os.type()),
      arch: List.to_string(:erlang.system_info(:system_architecture)),
      schedulers: System.schedulers_online()
    }
  end

  defp measure(dir, corpus, mode, opts) do
    c = EpisodeStore.open(dir, corpus, mode) |> Map.put(:supervisor, __MODULE__)

    samples =
      try do
        samples = EpisodeStore.populate(c, &EpisodeReplay.pending/1)
        if setup = opts[:prepare], do: setup.(c)
        samples
      after
        EpisodeStore.close(c)
      end

    {open_us, c} =
      :timer.tc(fn ->
        c = EpisodeStore.open(dir, corpus, mode)
        :ok = EpisodeStore.recover(c)
        Map.put(c, :supervisor, __MODULE__)
      end)

    try do
      c = if setup = opts[:reader], do: setup.(c), else: c

      EpisodeCompare.with_host(c, opts, fn ctx ->
        for phase <- [:cold, :warm] do
          profile(ctx, phase, samples, if(phase == :cold, do: open_us, else: 0))
        end
      end)
    after
      EpisodeStore.close(c)
    end
  end

  defp profile(c, phase, samples, open_us) do
    {cpu, _} = :erlang.statistics(:runtime)
    memory = :erlang.memory(:total)
    {elapsed, batch} = :timer.tc(fn -> EpisodeCompare.batch(c, phase) end)
    {after_cpu, _} = :erlang.statistics(:runtime)
    after_memory = :erlang.memory(:total)
    rows = batch.cases
    background = Map.get(batch, :background, %{calls: 0, cost_usd: 0})

    %{
      split: c.corpus.split,
      size: c.corpus.size,
      events: length(c.corpus.events),
      phase: phase,
      mode: c.mode,
      chronology: c.corpus.digest,
      quality: quality(rows),
      controls: Enum.map(batch.controls, &control/1),
      context: %{
        bytes: sum(rows, :bytes),
        admission_tokens: sum(rows, :admission_tokens),
        input_bytes: sum(rows, :input_bytes)
      },
      timings: %{
        capture_us: percentiles(samples.capture),
        lag_us: percentiles(samples.lag),
        retrieval_us: percentiles(Enum.map(rows, & &1.latency_us)),
        turn_us: percentiles(Enum.map(rows, & &1.total_us)),
        explicit_us: percentiles(for r <- rows, r.explicit != nil, do: r.explicit_us),
        reopen_us: open_us,
        batch_us: elapsed
      },
      resources: %{
        cpu_ms: after_cpu - cpu,
        vm_bytes_before: memory,
        vm_bytes_after: after_memory,
        store_bytes: EpisodeStore.retained(c.root),
        transcript_bytes: EpisodeStore.retained(Path.join(c.directory, "sessions"))
      },
      calls: %{
        scripted: batch.calls,
        pending_probe: if(phase == :cold, do: 1, else: 0),
        background: background.calls,
        hosted: 0,
        cost_usd: background.cost_usd,
        provider_tokens: nil
      },
      background: background,
      outcomes: Enum.map(rows, &outcome/1)
    }
  end

  defp control(row), do: Map.take(row, [:kind, :first, :delivered, :attempts, :outcome])

  defp outcome(row),
    do:
      Map.take(row, [
        :kind,
        :expected,
        :selected,
        :delivered,
        :explicit,
        :bytes,
        :outcome,
        :citations
      ])

  defp sum(rows, key), do: Enum.sum(Enum.map(rows, &Map.fetch!(&1, key)))
  defp hit?(r), do: r.expected != nil and r.delivered == [r.expected]

  defp quality(rows) do
    {positive, negative} = Enum.split_with(rows, & &1.expected)
    corrections = Enum.filter(rows, &(&1.kind == :correction))
    explicit = Enum.filter(positive, &(&1.explicit != nil))
    citations = Enum.sum(Enum.map(rows, &length(&1.citations)))
    # Delivered keys exist only after the independent source and freshness
    # checks. A stale delivery aborts the report before publication.
    verified = Enum.sum(Enum.map(rows, &length(&1.delivered)))

    %{
      answerable: length(positive),
      negative: length(negative),
      hits: Enum.count(rows, &hit?/1),
      selected: Enum.count(rows, & &1.selected),
      delivered: Enum.count(rows, &(&1.delivered != [])),
      abstentions: Enum.count(negative, &(&1.delivered == [])),
      false_recalls: Enum.count(negative, &(&1.delivered != [])),
      irrelevant: Enum.count(rows, &(&1.delivered != [] and not hit?(&1))),
      corrections: length(corrections),
      correction_hits: Enum.count(corrections, &hit?/1),
      explicit_answerable: length(explicit),
      top3_hits: Enum.count(explicit, &(&1.expected in &1.explicit)),
      citations: citations,
      verified: verified,
      stale: sum(rows, :stale)
    }
  end
end
