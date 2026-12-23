defmodule Lemieux.CLI.ProjectMemory.Index do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.{Encoder, Snapshot, Vectors}
  alias Lemieux.Embeddings
  alias Lemieux.RepositoryContext.Worker
  alias Lemieux.Store.JSONL
  alias Lemieux.Store.JSONL.Claim

  # A separate, non-blocking writer claim coalesces rebuilds across VMs.
  # The project lock is free while Ollama is working. A partial build never
  # participates in search, even if every row it did produce is current.
  @page 16
  @writer "memory-vectors"

  @doc "Checks for an index build in the project directory."
  @spec building?(directory :: Path.t()) :: boolean()
  def building?(directory), do: JSONL.claimed?(%{dir: directory}, @writer)

  # A repair must be able to replace even a well-formed but incorrect
  # vector. Start with no reusable rows. Keep the published file in place
  # until the same final checks as an incremental refresh permit a rename.
  @doc "Rebuilds the project's vectors for the selected encoder."
  @spec reindex(encoder :: Encoder.t()) :: {:ok, map()} | {:error, term()}
  def reindex(encoder) do
    bounded(
      fn ->
        with {:ok, snapshot} <- Snapshot.open(encoder),
             {:ok, _} <- claim(snapshot, &replace_all/1) do
          {:ok, Snapshot.stamp(snapshot)}
        end
      end,
      60_000
    )
  end

  defp replace_all(%{docs: docs} = s) when map_size(docs) == 0, do: load(s, true)

  defp replace_all(s) do
    with {:ok, space} <- Encoder.space(s.encoder), do: rebuild(s, empty(space))
  end

  @doc "Reconciles stored index entries with the current project sources."
  @spec reconcile(encoder :: Encoder.t()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def reconcile(encoder) do
    with {:ok, stamp} <- refresh(encoder, nil), do: {:ok, stamp.count}
  end

  @doc "Refreshes the index when the previous source stamp is stale."
  @spec refresh(encoder :: Encoder.t(), stamp :: map() | nil) :: {:ok, map()} | {:error, term()}
  def refresh(encoder, stamp) do
    bounded(fn -> do_refresh(encoder, stamp) end, 60_000)
  end

  defp do_refresh(encoder, stamp) do
    if Snapshot.unchanged?(encoder, stamp) and present?(encoder, stamp) do
      {:ok, stamp}
    else
      with {:ok, snapshot} <- Snapshot.open(encoder),
           {:ok, _} <- load(snapshot, true) do
        {:ok, Snapshot.stamp(snapshot)}
      end
    end
  end

  defp present?(_, %{count: 0}), do: true

  defp present?(encoder, _) do
    File.regular?(Vectors.path(encoder.policy.directory))
  end

  @doc "Runs an index operation under a wall-clock timeout."
  @spec bounded(work :: (-> term()), timeout_ms :: pos_integer()) :: term()
  def bounded(work, timeout_ms) do
    case Worker.run(work, timeout_ms) do
      {:ok, {:error, :source_failed}} -> {:error, :unavailable}
      {:ok, result} -> result
      {:error, :timeout} -> {:error, :timeout}
      _ -> {:error, :unavailable}
    end
  end

  @doc "Loads the index for a snapshot and builds it when requested."
  @spec load(snapshot :: map(), build? :: boolean()) :: {:ok, map()} | {:error, term()}
  def load(%{docs: docs} = s, true) when map_size(docs) == 0 do
    with :ok <- Snapshot.commit(s, fn -> Vectors.clear(s.encoder.policy.directory) end),
         do: {:ok, %{rows: %{}}}
  end

  def load(snapshot, build?) do
    with {:ok, space} <- Encoder.space(snapshot.encoder) do
      index = read(snapshot, space)

      cond do
        complete?(snapshot, index) -> {:ok, index}
        build? -> claim(snapshot, &rebuild(&1, read(&1, space)))
        true -> {:error, :indexing}
      end
    end
  end

  defp read(s, space) do
    case Vectors.read(s.encoder.policy.directory) do
      {:ok, %{space: ^space} = index} -> index
      _ -> empty(space)
    end
  end

  defp empty(space), do: %{generation: nil, space: space, width: nil, rows: %{}}

  @doc "Checks that the index covers the documents in the snapshot."
  @spec complete?(snapshot :: map(), index :: map()) :: boolean()
  def complete?(s, index) do
    index.generation == s.generation and map_size(index.rows) == map_size(s.docs) and
      Enum.all?(Map.keys(s.docs), &Map.has_key?(index.rows, &1))
  end

  defp claim(s, work) do
    case Claim.acquire(s.encoder.policy.directory, @writer) do
      {:ok, token} ->
        try do
          work.(s)
        after
          Claim.release(token)
        end

      {:error, {:locked, _}} ->
        {:error, :indexing}

      error ->
        error
    end
  end

  defp rebuild(s, index) do
    kept = Map.take(index.rows, Map.keys(s.docs))
    base = %{index | generation: s.generation, rows: kept}
    missing = Map.drop(s.docs, Map.keys(kept))

    with {:ok, next} <- encode_pages(s, base, missing),
         :ok <- compatible(s.encoder, index.space),
         true <- complete?(s, next) or {:error, :incomplete},
         :ok <- Snapshot.commit(s, fn -> Vectors.write(s.encoder.policy.directory, next) end) do
      {:ok, next}
    end
  end

  defp encode_pages(s, base, missing) do
    missing
    |> Enum.chunk_every(@page)
    |> Enum.reduce_while({:ok, base}, fn page, {:ok, index} ->
      case encode_page(s, index, page) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  defp encode_page(s, index, page) do
    {ids, texts} = Enum.unzip(page)

    with true <- :erlang.iolist_size(texts) <= s.grant.max_bytes or {:error, :over_budget},
         :ok <- compatible(s.encoder, index.space),
         :ok <- Snapshot.check(s),
         {:ok, [first | _] = vectors} <- Embeddings.embed(s.encoder.embedder, :document, texts),
         true <- index.width in [nil, length(first)] or {:error, :incompatible} do
      rows = Map.new(Enum.zip(ids, vectors), fn {id, vector} -> {id, Vectors.pack(vector)} end)
      {:ok, %{index | width: length(first), rows: Map.merge(index.rows, rows)}}
    end
  end

  @doc "Checks the active encoder against a recorded vector space."
  @spec compatible(encoder :: Encoder.t(), space :: binary()) :: :ok | {:error, atom()}
  def compatible(encoder, space) do
    with {:ok, _} <- checked_digest(encoder, space), do: :ok
  end

  defp checked_digest(encoder, space) do
    case Encoder.identity(encoder) do
      {:ok, ^space, digest} -> {:ok, digest}
      {:ok, _, _} -> {:error, :incompatible}
      error -> error
    end
  end

  # Nothing derived from the vector leaves this boundary until the model,
  # entire caller-visible set and underlying generation have been checked
  # again. Include ranking in that interval. A previously hidden competitor
  # becoming readable invalidates the answer just like a removed source.
  @doc "Ranks an authorized query against the supplied snapshot and index."
  @spec query(
          snapshot :: map(),
          index :: map(),
          query :: String.t(),
          authorize :: function(),
          rank :: function()
        ) ::
          {:ok, term()} | {:error, term()} | :words
  def query(s, index, query, authorize, rank) do
    with {:ok, digest} <- checked_digest(s.encoder, index.space),
         {:ok, eligible} <- authorize.(),
         :ok <- Snapshot.check(s),
         {:ok, [vector]} <- Embeddings.embed(s.encoder.embedder, :query, [query]),
         true <- length(vector) == index.width or {:error, :incompatible},
         result = rank.(eligible, Vectors.pack(vector), digest),
         :ok <- compatible(s.encoder, index.space),
         {:ok, ^eligible} <- authorize.(),
         :ok <- Snapshot.check(s) do
      {:ok, result}
    else
      {:ok, _} -> {:error, :stale}
      error -> error
    end
  end
end
