defmodule Lemieux.CLI.ProjectMemory.RankingCorpusTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.ProjectMemory.{Index, Search}
  alias Lemieux.Embeddings
  alias LemieuxTest.ProjectSearchFixtures
  alias LemieuxTest.RankingFixtures, as: Corpus

  @moduletag :tmp_dir

  # Exercise the same enrolled, on-disk path as the comparison script.
  # Only development cases run in CI. The token hashes are a deterministic
  # regression check on ranking mechanics, never model qualification.
  test "development searches preserve verified revisions and first and top-three hits", c do
    floors = %{"billing" => {11, 14}, "release" => {15, 16}}
    projects = Corpus.projects("development")
    assert Enum.sort(Enum.map(projects, & &1.name)) == Enum.sort(Map.keys(floors))

    for project <- projects do
      dir = Path.join(c.tmp_dir, project.name)
      File.mkdir!(dir)
      context = ProjectSearchFixtures.setup_index(%{tmp_dir: dir})
      truth = Corpus.seed(context, project, true)

      embedder =
        Embeddings.new("hashed", fn _, texts -> {:ok, Enum.map(texts, &Corpus.hashed/1)} end)

      encoder = %{context.encoder | embedder: embedder, timeout_ms: 10_000}
      assert {:ok, count} = Index.reconcile(encoder)
      assert count == map_size(truth)

      ranks =
        for [id, text, expected] <- project.questions do
          assert {:ok, rows, nil} = Search.project(encoder, text, :interactive)
          sources = Enum.map(rows, &Corpus.source(&1, truth))
          assert Enum.uniq(sources) == sources, id
          check(expected, truth, sources)
        end

      {first, three} = Map.fetch!(floors, project.name)
      assert Enum.count(ranks, &(&1 == 0)) >= first
      assert Enum.count(ranks, &(&1 in 0..2)) >= three
    end
  end

  # Deliberate lookup can show related sources even for an unanswerable
  # prompt. The source and revision checks above apply to those rows too.
  defp check(nil, _, _), do: :unsupported

  defp check(pair, truth, sources) when is_list(pair) do
    for key <- pair, do: assert(elem(Map.fetch!(truth, key), 0) in sources)
    :conflict
  end

  defp check(key, truth, sources) do
    {id, _, _} = Map.fetch!(truth, key)
    Enum.find_index(sources, &(&1 == id))
  end
end
