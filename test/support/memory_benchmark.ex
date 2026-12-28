defmodule LemieuxTest.MemoryBenchmark do
  @moduledoc false

  alias Lemieux.CLI.Config
  alias Lemieux.CLI.ProjectMemory.Encoder
  alias Lemieux.{Contract, Embeddings, ID}
  alias Lemieux.Extensions.Workspace.Containment
  alias LemieuxTest.{Paths, ProjectSearchFixtures, RecallEvaluation}

  @spec with_directory(prefix :: String.t(), run :: (Path.t() -> result)) :: result
        when result: term()
  def with_directory(prefix, run) do
    root = Containment.real_path(System.tmp_dir!())
    dir = Paths.new_directory!(root, "lmx-" <> prefix <> "-" <> ID.generate())

    try do
      File.chmod!(dir, 0o700)
      run.(dir)
    after
      File.rm_rf!(dir)
    end
  end

  @spec encoder(context :: map(), opts :: keyword(), benchmark :: :ranking | :search) ::
          {Encoder.t() | nil, :counters.counters_ref()}
  def encoder(c, opts, benchmark) do
    {fallback, flags} =
      case benchmark do
        :ranking -> {"hashed", [memory_timeout_ms: 10_000]}
        :search -> {"fixture:local", []}
      end

    model = opts[:local] || fallback
    :ok = Config.update(c.config.path, &put_in(&1, ["memory_search", "model"], model))
    {:ok, config} = Config.load(c.config.path)
    calls = :counters.new(4, [])

    factory = fn name -> meter(source(benchmark, name, opts), calls, benchmark) end
    {Encoder.resolve(config, flags, c.policy, memory_encoder: factory), calls}
  end

  defp meter({base, digest}, calls, benchmark) do
    metered =
      Embeddings.new(base.id, fn role, texts ->
        :counters.add(calls, if(role == :query, do: 1, else: 2), 1)
        :counters.add(calls, 3, volume(benchmark, role, texts))
        base.encode.(role, texts)
      end)

    {metered,
     fn ->
       :counters.add(calls, 4, 1)
       digest.()
     end}
  end

  defp source(benchmark, name, opts) do
    if opts[:local] do
      port = Keyword.get(opts, :port, 11_434)
      {Embeddings.local(name, port), fn -> Encoder.local_digest(name, port) end}
    else
      scripted(benchmark, name)
    end
  end

  defp scripted(:ranking, name), do: RecallEvaluation.hashed(name)

  defp scripted(:search, _name) do
    {Embeddings.new("scripted", fn _, texts ->
       {:ok, Enum.map(texts, &ProjectSearchFixtures.vector/1)}
     end), fn -> {:ok, Contract.sha256("fixture")} end}
  end

  # Slot three measures bytes in ranking and document count in search.
  defp volume(:ranking, _, texts), do: :erlang.iolist_size(texts)
  defp volume(:search, :document, texts), do: length(texts)
  defp volume(:search, :query, _texts), do: 0
end
