defmodule Standing.Retrieval do
  @moduledoc """
  A one-result retrieval experiment. The embedding callback receives the
  question followed by the authorized candidate texts in a single batch.
  Use only a model approved for that data. No derived state survives a request.
  """
  alias Lemieux.Extensions.{AgentMemory, SourceMemory}
  alias Lemieux.Memory

  @doc "Frozen questions and expected values. A nil answer requires abstention."
  @spec questions() :: [{String.t(), String.t() | nil}]
  def questions do
    [
      {"Use print.format", "quartz"},
      {"Show test.command", "verify"},
      {"Set queue.delay", "jitter"},
      {"Prepare press exports", "quartz"},
      {"Run checks", "verify"},
      {"Configure retry backoff", "jitter"},
      {"How should we publish the proofs?", "quartz"},
      {"Validate this patch", "verify"},
      {"Space out failed attempts", "jitter"},
      {"Which output for the printer?", "quartz"},
      {"Execute the suite", "verify"},
      {"Handle transient failures", "jitter"},
      {"Summarize the garden", nil},
      {"Print the word hello", nil},
      {"Run a marathon", nil},
      {"Retry the test", nil},
      {"How many proofs were printed?", nil},
      {"Which checks failed?", nil}
    ]
  end

  @spec policy(
          memory :: Memory.t(),
          strategy :: :exact | :lexical | {:embedding, String.t(), function()}
        ) :: keyword()
  def policy(memory, strategy) do
    scope = Memory.scope(memory)

    epoch =
      case strategy do
        {:embedding, model, _} -> "embedding:" <> model
        method -> Atom.to_string(method)
      end

    [
      namespace: "retrieval",
      max_bytes: 1024,
      timeout_ms: 500,
      select: fn entry, ctx -> select(entry, ctx, memory, strategy) end,
      authorize: fn _ -> {:ok, scope, epoch, nil} end,
      lookup: fn ^scope, keys, nil -> Memory.recall(memory, keys) end
    ]
  end

  # SourceMemory also verifies the previous dispatch, grant and message digest.
  defp select(_, %{retry: %{}, session: session}, _, _) do
    case SourceMemory.receipt(session, "retrieval") do
      {:ok, %{"sources" => [ref]}} -> pinned(ref)
      _ -> :skip
    end
  end

  defp select(%{type: :user, payload: %{"text" => text}} = entry, ctx, m, strategy) do
    with true <- ctx.original_entry?.(entry) and byte_size(text) <= 4096,
         {:ok, rows} <- candidates(m, strategy, text),
         [_ | _] <- rows,
         {:ok, scores} <- scores(strategy, text, rows) do
      rows |> Enum.zip(scores) |> Enum.sort_by(&elem(&1, 1), :desc) |> best()
    else
      {:error, _} = error -> error
      _ -> :skip
    end
  end

  defp select(_, _, _, _), do: :skip

  defp best([{_, first}, {_, second} | _]) when first - second < 1.0e-8, do: :skip
  defp best([{row, score} | _]) when score > 0, do: pinned(row)
  defp best(_), do: :skip
  defp pinned(row), do: {:ok, [row["key"]], [row["revision"]]}

  # The exact baseline never enumerates the store. Only a single literal
  # dotted key qualifies in this corpus.
  defp candidates(m, :exact, text) do
    case Enum.filter(
           String.split(text),
           &(String.contains?(&1, ".") and AgentMemory.valid_key?(&1))
         ) do
      [key] -> Memory.recall(m, [key])
      _ -> :skip
    end
  end

  defp candidates(m, _, _), do: Memory.list(m)
  defp scores(:exact, _, [_]), do: {:ok, [1]}

  defp scores(:lexical, question, rows) do
    query = words(question)

    {:ok,
     Enum.map(rows, fn row ->
       MapSet.size(MapSet.intersection(query, words(document(row))))
     end)}
  end

  defp scores({:embedding, _model, embed}, question, rows) do
    with {:ok, [query | vectors]} when length(vectors) == length(rows) <-
           embed.([question | Enum.map(rows, &document/1)]),
         true <- length(query) in 1..2048 and Enum.all?(vectors, &(length(&1) == length(query))) do
      {:ok, Enum.map(vectors, &cosine(query, &1))}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp document(row), do: row["key"] <> " " <> row["excerpt"]

  defp words(text),
    do: String.downcase(text) |> String.split(~r/[^a-z0-9]+/, trim: true) |> MapSet.new()

  defp cosine(a, b) do
    norm = :math.sqrt(dot(a, a) * dot(b, b))
    if norm > 0, do: dot(a, b) / norm, else: 0
  end

  defp dot(a, b), do: Enum.sum(Enum.zip_with(a, b, &*/2))

  @doc "Offline fixture encoder. Three fixed concept axes, no training or model service."
  @spec concepts(texts :: [String.t()]) :: {:ok, [[integer()]]}
  def concepts(texts) do
    axes = [
      ~w(press print printer proofs publish exports),
      ~w(checks suite validate test),
      ~w(queue retry backoff attempts failures)
    ]

    vectors =
      for text <- texts do
        tokens = words(text)
        for terms <- axes, do: Enum.count(terms, &MapSet.member?(tokens, &1))
      end

    {:ok, vectors}
  end
end
