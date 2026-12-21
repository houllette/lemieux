# Run this file from the Lemieux checkout with MIX_ENV=test. The optional
# --on-device flag uses macOS NaturalLanguage and the installed Swift tools.
Code.require_file("episode_report.exs", __DIR__)

defmodule Standing.LocalRecallReport do
  @moduledoc false
  alias Lemieux.{Embeddings, ID}
  alias Lemieux.Extensions.Workspace.Containment
  alias Standing.{EpisodeAudit, EpisodeCorpus, EpisodeReport}

  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, []} = OptionParser.parse!(args, strict: [on_device: :boolean, output: :string])
    root = Path.join(Containment.real_path(System.tmp_dir!()), "lmx-local-" <> ID.generate())
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    previous_level = Logger.level()
    Logger.configure(level: :error)

    try do
      counters = :atomics.new(2, [])
      encoder = if opts[:on_device], do: encoder(root, counters)

      splits =
        for split <- [:validation, :coding] do
          base = if split == :coding, do: [:episodes, :aliases], else: [:episodes]
          extra = if split == :coding, do: [:vectors, :combined], else: [:vectors]
          modes = if encoder, do: base ++ extra, else: base

          result =
            EpisodeReport.run(root,
              sizes: [120],
              splits: [split],
              modes: modes,
              prepare: &EpisodeCorpus.approve_aliases/1,
              reader: fn c -> if c.mode in extra, do: Map.put(c, :embedder, encoder), else: c end
            )

          Enum.map(
            result.runs,
            &Map.take(&1, [
              :split,
              :mode,
              :size,
              :phase,
              :quality,
              :context,
              :chronology,
              :timings,
              :calls
            ])
          )
        end

      runs = List.flatten(splits)
      verify!(runs)
      recorded = :atomics.get(counters, 1)
      expected = 38 * Enum.count(runs, &(&1.mode in [:vectors, :combined]))
      if recorded != expected, do: raise("missing or unexpected encoder calls")

      report = %{
        encoder: encoder && encoder.id,
        calls: recorded,
        encoding_us: :atomics.get(counters, 2),
        alias_count: map_size(EpisodeCorpus.aliases()),
        runs: runs
      }

      body = EpisodeReport.compact(report)
      if path = opts[:output], do: File.write!(path, body), else: IO.write(body)
    after
      Logger.configure(level: previous_level)
      File.rm_rf!(root)
    end
  end

  defp verify!(runs) do
    for r <- runs do
      q = r.quality
      EpisodeAudit.pins!({q.stale, q.irrelevant, q.correction_hits}, {0, 0, 2})
      EpisodeAudit.pins!(q.verified, q.citations)

      if r.mode in [:vectors, :combined] do
        baseline = if r.mode == :vectors, do: :episodes, else: :aliases

        prior =
          Enum.find(runs, &(&1.mode == baseline and &1.phase == r.phase and &1.split == r.split))

        EpisodeAudit.pins!({q.hits, r.context.bytes}, {prior.quality.hits, prior.context.bytes})
      end
    end
  end

  defp encoder(root, counters) do
    bin = Path.join(root, "sentence-vectors")
    {_, 0} = System.cmd("swiftc", [Path.join(__DIR__, "sentence_vectors.swift"), "-o", bin])
    %{"revision" => rev, "dimensions" => dims} = encode(root, bin, ["Probe"])

    Embeddings.new("macOS-English-#{rev}-#{dims}", fn _, texts ->
      EpisodeAudit.clean!(texts)

      {us, %{"revision" => ^rev, "dimensions" => ^dims, "vectors" => vectors}} =
        :timer.tc(fn -> encode(root, bin, texts) end)

      :atomics.add(counters, 1, 1)
      :atomics.add(counters, 2, us)
      {:ok, vectors}
    end)
  end

  defp encode(root, bin, texts) do
    file = Path.join(root, ID.generate())

    try do
      File.write!(file, JSON.encode!(texts))
      {bytes, 0} = System.cmd(bin, [file])
      JSON.decode!(bytes)
    after
      File.rm(file)
    end
  end
end

Standing.LocalRecallReport.run(System.argv())
