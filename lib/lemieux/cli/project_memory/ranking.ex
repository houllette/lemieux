defmodule Lemieux.CLI.ProjectMemory.Ranking do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.Snapshot
  alias Lemieux.Contract
  alias Lemieux.Memory.Terms

  @minimum 0.30
  @k 4

  # Retain the key's approved span as a digest. A revision alone identifies
  # the original transcript entry, which can contain several decisions.
  @doc "Builds a reference to a decision key and its source span."
  @spec key_ref(row :: map()) :: map()
  def key_ref(row) do
    row
    |> Map.take(~w(key kind session_id entry_id revision))
    |> Map.put("span", Snapshot.id(row))
  end

  @doc "Pairs retrieved documents with scores and query evidence."
  @spec candidates(documents :: [map()], query :: map(), scores :: [float()]) :: [map()]
  def candidates(documents, query, scores) do
    Enum.zip_with(documents, scores, &candidate(&1, query, &2))
  end

  @doc "Builds a decision document for comparison with the current query."
  @spec key_document(row :: map(), query :: map()) :: map()
  def key_document(row, query) do
    terms = MapSet.new(Terms.document(row["key"] <> " " <> row["excerpt"]))

    %{
      pin: key_ref(row),
      time: div(row["source_us"], 1_000_000),
      words: Enum.filter(query.words, &MapSet.member?(terms, &1)),
      alias: nil,
      text: row["excerpt"]
    }
  end

  defp normalize(text), do: text |> String.trim() |> String.downcase()

  @doc "Returns the source identity used to group related candidates."
  @spec source(row :: map()) :: tuple()
  def source(%{pin: pin, text: text}), do: source(pin, text)
  def source(%{"excerpt" => text} = row), do: source(row, text)
  def source(pin), do: {pin["session_id"], pin["entry_id"], pin["source_revision"], pin["range"]}

  defp source(pin, text) do
    revision = pin["source_revision"] || pin["revision"]
    {pin["session_id"], pin["entry_id"], revision, Contract.sha256(text)}
  end

  defp candidate(row, query, similarity) do
    pin = row.pin

    %{
      pin: pin,
      source: source(pin, row.text),
      compatible: Terms.compatible?(query.words, row.words),
      exact_alias: row.alias != nil and normalize(row.alias) == normalize(query.text),
      lexical: length(row.words) / max(length(query.words), 1),
      semantic: similarity,
      tie: {-row.time, pin["episode_id"] || pin["key"], pin["offset"]}
    }
  end

  # Rank sources across both stores before taking a single limit. A second
  # route to the same quote must neither vote twice nor crowd out disagreement.
  # Neither this result nor the scores confer permission to insert anything.
  @doc "Orders the candidates and limits the resulting selection."
  @spec rank(candidates :: [map()], limit :: pos_integer()) :: map()
  def rank(candidates, limit) do
    rows = distinct(candidates)
    words = Enum.filter(rows, &(&1.lexical > 0))

    vectors =
      rows |> Enum.filter(&vector_match?/1) |> Enum.sort_by(& &1.semantic, :desc)

    # A single incidental "after" among eight terms should not carry the
    # same vote as a full match. Scale the word list by its best coverage.
    lexical = ranks(words, :lexical, List.first(words, %{lexical: 0}).lexical)
    semantic = ranks(vectors, :semantic, 1)

    ranked =
      rows
      |> Enum.filter(&(&1.lexical > 0 or &1.semantic >= @minimum))
      |> Enum.sort_by(fn row ->
        score = Map.get(lexical, row.source, 0) + Map.get(semantic, row.source, 0)
        {not row.exact_alias, -score, -row.semantic, -row.lexical, row.tie}
      end)

    %{outcome: outcome(ranked, words), pins: Enum.map(Enum.take(ranked, limit), & &1.pin)}
  end

  @doc "Checks whether vector evidence supports the matched row."
  @spec vector_match?(row :: map()) :: boolean()
  def vector_match?(row), do: row.semantic >= @minimum

  defp distinct(candidates) do
    candidates
    |> Enum.filter(& &1.compatible)
    |> Enum.sort_by(&{not &1.exact_alias, -&1.lexical, -&1.semantic, &1.tie})
    |> Enum.uniq_by(& &1.source)
  end

  # Reciprocal rank fusion avoids adding a cosine to a fraction of words.
  # Equal scores share a rank. Giving a hundred tied hits consecutive votes
  # would turn iteration order into relevance.
  defp ranks(rows, field, strength) do
    rows
    |> Enum.with_index(1)
    |> Enum.reduce({%{}, nil, nil}, fn {row, n}, {acc, prev, weight} ->
      score = Map.fetch!(row, field)
      value = if score == prev, do: weight, else: strength / (@k + n)
      {Map.put(acc, row.source, value), score, value}
    end)
    |> elem(0)
  end

  # Evaluate competing support before truncation. A high cosine cannot
  # resolve two current decisions that both cover the requested facts.
  defp outcome([], _), do: :miss

  defp outcome(_, [a, b | _]) when a.lexical >= 2 / 3 and a.lexical - b.lexical < 0.1,
    do: :conflict

  defp outcome([a, b | _], _) when a.lexical == b.lexical and a.semantic == b.semantic,
    do: :conflict

  defp outcome(_, _), do: :ranked
end
