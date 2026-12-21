defmodule LemieuxTest.RankingFixtures do
  @moduledoc false

  alias Lemieux.{Contract, Embeddings, Entry}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Memory.Episodes
  alias LemieuxTest.ProjectSearchFixtures, as: Fixture

  @root Path.expand("../fixtures/memory_ranking", __DIR__)

  @spec projects(split :: String.t()) :: [map()]
  def projects("fresh"),
    do: read(Path.expand("../fixtures/memory_recheck", __DIR__), "final")

  def projects("final"),
    do: read(Path.expand("../fixtures/memory_qualification", __DIR__), "final")

  def projects(split) when split in ["development", "holdout"], do: read(@root, split)

  defp read(root, split) do
    for line <- File.stream!(Path.join(root, "SHA256SUMS")),
        [digest, file] = String.split(line),
        String.starts_with?(file, split <> "/") do
      bytes = File.read!(Path.join(root, file))
      ^digest = Contract.sha256(bytes)
      %{"records" => records, "questions" => questions} = JSON.decode!(bytes)

      %{
        name: Path.basename(file, ".json"),
        digest: digest,
        records: records,
        questions: questions
      }
    end
  end

  # Derive the expected identity from the entry submitted to storage, never
  # from the search results. Two routes to the same span count as one hit.
  @spec seed(context :: map(), project :: map(), aliases? :: boolean()) :: map()
  def seed(c, project, aliases?) do
    Enum.with_index(project.records, 1)
    |> Enum.reduce(%{}, fn {[name, text | opts], n}, acc ->
      options = List.first(opts, %{})
      entry = entry(text, 2 * n)
      identity = put(c, name, entry, options, aliases?)
      acc = if options["withdraw"], do: acc, else: Map.put(acc, name, identity)

      if key = options["also"] do
        Map.put(acc, key, put(c, key, entry, %{}, false))
      else
        acc
      end
    end)
  end

  defp entry(text, n) do
    Entry.new(:user, %{"text" => text},
      id: "decision-#{n}",
      seq: n,
      at: DateTime.add(~U[2025-01-01 00:00:00Z], n)
    )
  end

  defp put(c, "@" <> id, entry, opts, aliases?) do
    parents =
      if old = opts["previous"] do
        {:ok, revision} = record(c, id, entry(old, entry.seq - 1), [])
        [revision]
      else
        []
      end

    {:ok, revision} = record(c, id, entry, parents)
    if opts["withdraw"], do: :ok = Episodes.forget(c.grant, revision)

    if aliases? and is_binary(opts["alias"]) do
      hint = %{text: opts["alias"], generator: "operator-alias-v1"}
      {:ok, _} = Episodes.summarize(c.grant, revision, hint)
    end

    {entry.id, Contract.sha256(Entry.encode!(entry)), revision}
  end

  defp put(c, key, entry, opts, _) do
    target = {:project, c.dir}

    previous =
      if old = opts["previous"] do
        prior = entry(old, entry.seq - 1)
        {:ok, _} = Storage.put(target, "fixture", prior, key, old)
        prior.id
      end

    {:ok, _} = Storage.put(target, "fixture", entry, key, entry.payload["text"], previous)
    {entry.id, Contract.sha256(Entry.encode!(entry)), nil}
  end

  defp record(c, id, entry, parents) do
    attrs = %{id: id, supersedes: parents}
    source = {"fixture", entry, %{kind: :decision, excerpt: entry.payload["text"]}}
    Episodes.put(c.grant, attrs, [source])
  end

  @spec source(row :: map(), truth :: map()) :: String.t()
  def source(row, truth) do
    identity =
      {row["entry_id"], row["source_revision"] || row["revision"], row["episode_revision"]}

    ^identity = Map.fetch!(truth, row["key"])
    row["entry_id"]
  end

  # A deterministic token hash exercises the real index and tie handling
  # offline. It has no answer key, synonym dictionary or model-quality claim.
  @spec hashed(text :: String.t()) :: [non_neg_integer()]
  def hashed(text) do
    counts =
      text |> Lemieux.Memory.search_terms() |> Enum.frequencies_by(&:erlang.phash2(&1, 128))

    [1 | for(i <- 0..127, do: Map.get(counts, i, 0))]
  end

  # Controlled geometry for the #333 regression. Every unrelated entry has
  # cosine 0.90, the single intended source 1.0, and no query shares a word.
  @spec competition(context :: map()) :: {struct(), [{String.t(), String.t()}]}
  def competition(c) do
    :ok = Fixture.seed(c, 512, 128)

    history =
      for n <- [1, 2, 40, 100, 256, 320, 398, 480, 501, 511, 512] do
        text = if n == 1, do: "Use quartz for press exports.", else: "Deploy service #{n}."
        {text, "@item-#{n}"}
      end

    keys =
      for n <- [1, 2, 30, 90, 128] do
        text = if n == 1, do: "Use letter paper.", else: "Internal setting #{n}."
        {"rule.#{n} " <> text, "rule.#{n}"}
      end

    targets = Enum.with_index(history ++ keys)
    query = fn i -> "paraphrase" <> <<97 + i>> end
    ids = for {{doc, _}, i} <- targets, t <- [doc, query.(i)], into: %{}, do: {t, i}
    size = length(targets)

    vector = fn text ->
      slot = Map.get(ids, text, size)
      [3 | for(n <- 0..size, do: if(n == slot, do: 1, else: 0))]
    end

    encoder = Embeddings.new("competition", fn _, texts -> {:ok, Enum.map(texts, vector)} end)
    {%{c.encoder | embedder: encoder}, for({{_, name}, i} <- targets, do: {query.(i), name})}
  end
end
