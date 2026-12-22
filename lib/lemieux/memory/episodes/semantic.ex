defmodule Lemieux.Memory.Episodes.Semantic do
  @moduledoc false

  alias Lemieux.{Embeddings, Memory.Episodes}
  alias Lemieux.Memory.Episodes.Evidence
  alias Lemieux.RepositoryContext.Worker

  # Keep a bounded, request-local index. No vectors, query text or excerpt
  # caches survive a change of encoder, grant, source, or permission epoch.
  @max_records 128
  @min_similarity 0.30

  @doc "Ranks episode results in a bounded index under a current reader grant."
  @spec rank(
          grant :: Episodes.t(),
          query :: map(),
          opts :: keyword(),
          access :: map(),
          authorize :: (-> term())
        ) :: {:ok, [map()]} | {:error, term()}
  def rank(grant, query, opts, access, authorize) do
    work = fn ->
      {module, state} = grant.backend
      # Remove only the word condition. The backend applies the task,
      # origin, kind, date and tag filters before the recency bound.
      filter = %{query | words: [], text: nil, limit: @max_records}

      with :ok <- authorize.(),
           {:ok, [_ | _] = pins} when length(pins) <= @max_records <-
             module.candidates(state, access, filter),
           true <- permitted?(pins, access) do
        score(grant, query.text, pins, opts[:embedder], authorize)
      else
        {:error, _} = error -> error
        _ -> :offline
      end
    end

    case Worker.run(work, Keyword.get(opts, :timeout_ms, 150)) do
      {:ok, {:ok, pins}} -> {:ok, pins}
      {:ok, {:error, reason}} when reason in [:stale, :capture_pending] -> {:error, reason}
      _ -> {:ok, []}
    end
  end

  defp permitted?(pins, access) do
    Enum.all?(pins, fn pin ->
      Evidence.valid_ref?(pin) and pin["collection"] == access.binding and access.permit.(pin)
    end)
  end

  defp score(grant, text, pins, encoder, authorize) do
    with :ok <- authorize.(),
         {:ok, [q]} <- Embeddings.embed(encoder, :query, [text]),
         :ok <- authorize.(),
         {:ok, docs} <- documents(grant, pins),
         true <- Episodes.verified(grant, pins) == pins or {:error, :stale},
         :ok <- authorize.(),
         {:ok, [first | _] = vectors} when length(first) == length(q) <-
           Embeddings.embed(encoder, :document, docs),
         :ok <- authorize.(),
         true <- Episodes.verified(grant, pins) == pins or {:error, :stale} do
      ranked = Enum.zip_with(pins, vectors, &{Embeddings.cosine(q, &2), &1})

      {:ok,
       ranked
       |> Enum.filter(&(elem(&1, 0) >= @min_similarity))
       |> Enum.sort_by(&elem(&1, 0), :desc)
       |> Enum.map(&elem(&1, 1))}
    else
      {:error, _} = error -> error
      _ -> :offline
    end
  end

  # Fetch again after the query callback, in ordinary bounded batches.
  # Preserve exact revisions. Never encode a generated hint or metadata.
  defp documents(grant, pins) do
    pins
    |> Enum.chunk_every(grant.max_results)
    |> Enum.reduce_while({:ok, []}, fn batch, {:ok, docs} ->
      append(grant, batch, docs)
    end)
  end

  defp append(grant, batch, docs) do
    case Episodes.fetch(grant, batch) do
      {:ok, rows} ->
        next = docs ++ Enum.map(rows, & &1["excerpt"])

        if :erlang.iolist_size(next) <= grant.max_bytes,
          do: {:cont, {:ok, next}},
          else: {:halt, :offline}

      error ->
        {:halt, error}
    end
  end

  # Alternate ranks to preserve literal matches without requiring cosine
  # scores to have the same scale as word coverage. Apply one final limit.
  @doc "Combines lexical and semantic matches up to the result limit."
  @spec merge(words :: term(), semantic :: list(), limit :: integer()) :: term()
  def merge(words, [], _), do: {:ok, words}

  def merge(words, ranked, limit) when length(words) <= limit do
    {:ok, alternate(words, ranked) |> Enum.uniq() |> Enum.take(limit)}
  end

  def merge(_, _, _), do: {:error, :invalid_evidence}

  defp alternate([], more), do: more
  defp alternate([row | rest], more), do: [row | alternate(more, rest)]
end
