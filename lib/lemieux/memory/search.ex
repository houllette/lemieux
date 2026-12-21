defmodule Lemieux.Memory.Search do
  @moduledoc false
  alias Lemieux.{Embeddings, Memory}
  alias Lemieux.Memory.{Focus, Terms}
  alias Lemieux.RepositoryContext.Worker

  # A scope has at most 128 keys. A scan avoids maintaining another durable
  # copy of withdrawn text. Read the shortlist again after any encoder call.
  @defaults [limit: 3, embedder: nil, min_score: 0.30, timeout_ms: 150]
  @common ~w(a an and are as at be by did do does for from had has have how i in is it my of on or our should that the this to was we what when where which with you)

  @spec run(memory :: Memory.t(), query :: String.t(), opts :: keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def run(memory, query, opts) do
    with {:ok, opts} <- options(query, opts) do
      bounded_lookup(memory, query, opts)
    end
  end

  # A user-initiated search can still answer from fresh local evidence
  # when an optional encoder times out. Never replay an old shortlist.
  @spec explicit(memory :: Memory.t(), query :: String.t(), options :: keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def explicit(memory, query, options) do
    case run(memory, query, options) do
      {:error, reason} = error when reason in [:timeout, :unavailable] ->
        if options[:embedder],
          do: run(memory, query, Keyword.delete(options, :embedder)),
          else: error

      other ->
        other
    end
  end

  defp bounded_lookup(memory, query, opts) do
    case Worker.run(fn -> lookup(memory, query, opts) end, opts[:timeout_ms]) do
      {:ok, {:error, :source_failed}} -> {:error, :unavailable}
      {:ok, outcome} -> outcome
      {:error, :timeout} -> {:error, :timeout}
      _ -> {:error, :unavailable}
    end
  end

  defp options(query, opts) do
    with true <- valid_query?(query) and Keyword.keyword?(opts),
         {:ok, opts} <- Keyword.validate(opts, @defaults),
         true <- opts[:limit] in 1..8 and opts[:timeout_ms] in 1..10_000,
         true <- is_number(opts[:min_score]) and opts[:min_score] > 0 and opts[:min_score] <= 1,
         true <- is_nil(opts[:embedder]) or is_struct(opts[:embedder], Embeddings) do
      {:ok, opts}
    else
      _ -> {:error, :invalid_query}
    end
  end

  @spec valid_query?(query :: term()) :: boolean()
  def valid_query?(query),
    do:
      is_binary(query) and byte_size(query) in 1..1024 and String.valid?(query) and
        String.trim(query) != ""

  defp lookup(memory, query, opts) do
    with {:ok, rows} <- select(memory, query, opts, :explicit),
         [_ | _] <- rows,
         {:ok, current} <- Memory.recall(memory, Enum.map(rows, & &1["key"])) do
      if rows == current, do: {:ok, current}, else: {:error, :stale}
    else
      [] -> {:ok, []}
      other -> other
    end
  end

  @spec select(
          memory :: Memory.t(),
          query :: String.t(),
          opts :: keyword(),
          mode :: :explicit | :automatic
        ) ::
          {:ok, [map()]} | {:error, term()}
  def select(memory, query, opts, mode) do
    if mode == :automatic and not Focus.eligible?(query) do
      {:ok, []}
    else
      select_eligible(memory, query, opts, mode)
    end
  end

  defp select_eligible(memory, query, opts, mode) do
    with {:ok, rows} <- Memory.list(memory) do
      eligible =
        if mode == :automatic, do: Enum.filter(rows, &(&1["kind"] == "decision")), else: rows

      current? = fn -> Memory.list(memory) == {:ok, rows} end
      literal = String.downcase(String.trim(query))

      case Enum.find(eligible, &(&1["key"] == literal)) do
        nil -> rank(eligible, query, opts, mode, current?)
        row -> {:ok, [row]}
      end
    end
  end

  defp rank([], _, _, _, _), do: {:ok, []}

  defp rank(rows, query, opts, mode, current?) do
    with {:ok, scores} <- similarities(opts[:embedder], query, rows, current?) do
      scored(rows, query, scores, opts, mode)
    end
  end

  # The CLI can supply similarities for this exact authorized snapshot.
  # Keep word coverage, thresholds and ties identical to request-local search.
  @doc false
  @spec ranked(rows :: [map()], query :: String.t(), scores :: [float()], limit :: pos_integer()) ::
          {:ok, [map()]}
  def ranked(rows, query, scores, limit) when length(rows) == length(scores) do
    scored(rows, query, scores, Keyword.put(@defaults, :limit, limit), :explicit)
  end

  defp scored(rows, query, scores, opts, mode) do
    words = Terms.query(query)

    Enum.zip(rows, scores)
    |> Enum.map(fn {row, similarity} ->
      score(row, words, similarity, opts[:min_score], mode)
    end)
    |> Enum.sort_by(fn {score, row, _} -> {-score, row["key"]} end)
    |> choose(mode, opts[:limit])
  end

  defp score(row, words, similarity, threshold, mode) do
    terms = MapSet.new(Terms.document(document(row)))
    matched = Enum.filter(words, &MapSet.member?(terms, &1))
    matches = length(matched)
    lexical = matches / max(length(words), 1)
    # A shared topic often fails to answer the question. Apply the
    # automatic margin even to a runner-up just below the threshold.
    literal = if mode == :explicit, do: matches > 0, else: matches >= 2 and lexical >= 2 / 3

    if mode == :automatic and not Terms.compatible?(words, matched),
      do: {0.0, row, false},
      else: {lexical + similarity, row, literal or similarity >= threshold}
  end

  defp choose([{a, _, _}, {b, _, _} | _], :automatic, _) when a - b < 0.1, do: {:ok, []}
  defp choose([{_, row, true} | _], :automatic, _), do: {:ok, [row]}
  defp choose(_, :automatic, _), do: {:ok, []}

  defp choose(scored, :explicit, limit),
    do: {:ok, Enum.take(for({_, row, true} <- scored, do: row), limit)}

  defp document(row), do: row["key"] <> " " <> row["excerpt"]

  @spec terms(text :: String.t()) :: [String.t()]
  def terms(text) do
    text
    |> String.normalize(:nfkc)
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{M}\p{N}]+/u, trim: true)
    |> Enum.reject(&(&1 in @common))
  end

  defp similarities(nil, _, rows, _), do: {:ok, List.duplicate(0.0, length(rows))}

  defp similarities(encoder, query, rows, current?) do
    with {:ok, [q]} <- Embeddings.embed(encoder, :query, [query]),
         true <- current?.(),
         {:ok, [first | _] = vectors} when length(first) == length(q) <-
           Embeddings.embed(encoder, :document, Enum.map(rows, &document/1)),
         true <- current?.() do
      {:ok, Enum.map(vectors, &Embeddings.cosine(q, &1))}
    else
      false -> {:error, :stale}
      _ -> {:error, :unavailable}
    end
  end
end
