defmodule Lemieux.CLI.ProjectMemory.Snapshot do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Capture, Encoder, Store}
  alias Lemieux.{Contract, Memory}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.AgentMemory.Storage.Project
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.{Catalog, Evidence, Journal, Query}

  # Take a stock reader grant, never operator or model-write authority.
  # Opening the journal once avoids re-reading 512 files for every page.
  # The immutable catalog is confined to this lookup or reconciliation.
  @doc "Opens a consistent view of the available keys, history and documents."
  @spec open(encoder :: Encoder.t()) :: {:ok, map()} | {:error, term()}
  def open(%{policy: policy} = encoder) do
    with true <- Encoder.active?(encoder) or {:error, :disabled},
         {:ok, grant} <- ProjectMemory.grant(policy, :read, true),
         memory = ProjectMemory.decisions(policy),
         {:ok, keys} <- Memory.list(memory),
         {:ok, journal, manifest, catalog} <- Store.snapshot(policy, :existing),
         {:ok, snapshot} <- build(encoder, grant, memory, keys, {journal, manifest, catalog}, nil),
         :ok <- check(snapshot),
         do: {:ok, snapshot}
  end

  # A passive lookup has already opened the journal and read the keys.
  # Prepare immutable pins and word matches once. This cut is provisional
  # until Index.query checks the complete inventory under the writer lock.
  # It cannot build or publish an index.
  @doc "Builds a snapshot from a prior authorized read."
  @spec from_read(encoder :: Encoder.t(), keys :: list(), catalog :: tuple(), query :: map()) ::
          {:ok, map()} | {:error, term()}
  def from_read(%{policy: policy} = encoder, keys, catalog, query) do
    with true <- Encoder.active?(encoder) or {:error, :disabled},
         {:ok, grant} <- ProjectMemory.grant(policy, :read, true) do
      build(encoder, grant, ProjectMemory.decisions(policy), keys, catalog, query)
    end
  end

  defp build(encoder, grant, memory, keys, {journal, manifest, catalog}, query) do
    with {:ok, rows, prepared} <- decisions(catalog, grant, query) do
      docs = documents(keys ++ rows)

      expires =
        Enum.min(for(row <- keys ++ rows, row["expires_at"], do: row["expires_at"]), fn ->
          :infinity
        end)

      generation = Contract.sha256([manifest, Enum.sort(Map.keys(docs))])

      snapshot = %{
        encoder: encoder,
        grant: grant,
        memory: memory,
        journal: journal,
        manifest: manifest,
        catalog: catalog,
        keys: keys,
        history: rows,
        prepared: prepared,
        docs: docs,
        generation: generation,
        expires: expires
      }

      {:ok, snapshot}
    end
  end

  @doc "Identifies a pinned selection by its recorded source identity."
  @spec fingerprint(pin :: map()) :: binary()
  def fingerprint(pin) do
    ref = [pin["entry_id"], pin["source_revision"] || pin["revision"]]
    Contract.sha256(JSON.encode!(ref))
  end

  # A receipt stores no text or lookup capability. Resolve the fingerprint
  # in a fresh, authorized cut, refusing even a duplicate match. Reuse the
  # same eligibility and publication checks as the index without requiring
  # a working encoder or rerunning a query.
  @doc "Reopens a unique suggestion by fingerprint against the current sources."
  @spec suggestion(encoder :: Encoder.t(), fingerprint :: binary()) ::
          {:ok, map()} | {:error, :no_suggestion}
  def suggestion(encoder, fingerprint) do
    with {:ok, s} <- open(encoder),
         [row] <- Enum.filter(s.keys ++ s.history, &(fingerprint(&1) == fingerprint)),
         true <- Map.has_key?(s.docs, id(row)),
         :ok <- check(s) do
      {:ok, if(row["episode_id"], do: ProjectMemory.reference(row), else: row)}
    else
      _ -> {:error, :no_suggestion}
    end
  end

  defp decisions(catalog, grant, question) do
    with {:ok, access} <- Episodes.embedding_access(grant),
         {:ok, query} <- Query.new(%{kind: :decision}, [], 512),
         query = if(question, do: %{query | words: question.words}, else: query),
         pins = Catalog.candidates(catalog, access.binding, query),
         true <- length(pins) <= 512 or {:error, :capacity},
         {:ok, rows} <- verify_pages(pins, catalog, access, grant) do
      {:ok, rows, if(question, do: pins)}
    end
  end

  defp verify_pages(pins, catalog, access, grant) do
    pins
    |> Enum.map(& &1.pin)
    |> Enum.filter(access.permit)
    |> Enum.chunk_every(grant.max_results)
    |> Enum.reduce_while({:ok, []}, &page(&1, &2, catalog, access, grant.max_bytes))
  end

  # The stock reader is fixed for the in-memory scan. Revalidate its
  # epoch and readiness after assembling the snapshot and before each
  # disclosure, outside the journal lock.
  defp page(pins, {:ok, acc}, catalog, access, max_bytes) do
    pairs = Enum.map(pins, &{&1["key"], &1["revision"]})

    with {:ok, rows} <- Catalog.fetch(catalog, access.binding, pairs, 0),
         true <- byte_size(JSON.encode!(rows)) <= max_bytes,
         true <- Enum.map(rows, &Evidence.ref/1) == pins,
         true <- Enum.all?(rows, &Evidence.valid?/1) and Enum.all?(pins, access.permit) do
      {:cont, {:ok, rows ++ acc}}
    else
      _ -> {:halt, {:error, :stale}}
    end
  end

  defp documents(rows) do
    for row <- rows,
        text = document(row),
        is_binary(text) and not Capture.sensitive?(text),
        into: %{},
        do: {id(row), text}
  end

  defp document(%{"kind" => "decision"} = row), do: row["key"] <> " " <> row["excerpt"]
  defp document(%{"event" => "decision", "attribution" => "user"} = row), do: row["excerpt"]
  defp document(_), do: nil

  # The episode revision already covers its exact source and collection.
  # A named key's revision alone identifies the entry, not the approved span.
  @doc "Returns the document identity for a source row."
  @spec id(row :: map()) :: binary()
  def id(%{"kind" => "episode", "revision" => revision}), do: revision
  def id(row), do: Contract.digest(row, ["scope"])

  # A cheap change detector for other terminals. This stamp cannot grant
  # access to search results. Queries always take a fresh validated snapshot.
  @doc "Records the source state used to detect later changes."
  @spec stamp(snapshot :: map()) :: map()
  def stamp(s) do
    %{
      manifest: s.manifest,
      keys: Enum.map(s.keys, &id/1),
      expires: s.expires,
      count: map_size(s.docs),
      checked: System.monotonic_time(:millisecond)
    }
  end

  @doc "Checks the current sources against a previously recorded stamp."
  @spec unchanged?(encoder :: Encoder.t(), stamp :: map() | nil) :: boolean()
  def unchanged?(_, nil), do: false

  def unchanged?(encoder, stamp) do
    dir = encoder.policy.directory

    with true <- Encoder.active?(encoder),
         true <- System.monotonic_time(:millisecond) - stamp.checked < 60_000,
         true <- stamp.expires > System.system_time(:second),
         true <- Journal.generation(%{path: Path.join(dir, "history")}) == {:ok, stamp.manifest},
         {:ok, keys} <- Storage.list({:project, dir}) do
      Enum.map(keys, &id/1) == stamp.keys
    else
      _ -> false
    end
  end

  @doc "Validates a snapshot before its results are used."
  @spec check(snapshot :: map()) :: :ok | {:error, term()}
  def check(snapshot), do: commit(snapshot, fn -> :ok end)

  # All CLI journal writes and all key writes take this same parent lock.
  # Never wait for the service or execute external policy while holding it.
  @doc "Publishes an index only while the snapshot is current."
  @spec commit(snapshot :: map(), publish :: (-> term())) :: term()
  def commit(%{encoder: encoder} = snapshot, publish) do
    with true <- Encoder.active?(encoder) or {:error, :disabled},
         {:ok, _} <- Episodes.embedding_access(snapshot.grant) do
      Project.locked(encoder.policy.directory, fn -> publish_if_current(snapshot, publish) end)
    end
  end

  defp publish_if_current(snapshot, publish) do
    if current?(snapshot), do: publish.(), else: {:error, :stale}
  end

  defp current?(snapshot) do
    policy = snapshot.encoder.policy

    with true <- ProjectMemory.current?(policy),
         true <- Journal.generation(snapshot.journal) == {:ok, snapshot.manifest},
         {:ok, slots} <- Project.all_slots(policy.directory) do
      Enum.map(Storage.active(slots), &id/1) == Enum.map(snapshot.keys, &id/1) and
        snapshot.expires > System.system_time(:second)
    else
      _ -> false
    end
  end
end
