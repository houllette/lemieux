defmodule Lemieux.Memory.Episodes.Journal do
  @moduledoc false

  alias Lemieux.{Contract, Store}
  alias Lemieux.Extensions.SourceMemory.Index.Disk
  alias Lemieux.Memory.Episodes.{Catalog, Event}
  alias Lemieux.Store.JSONL
  alias Lemieux.Store.JSONL.Claim

  @lock "episodes"
  @manifest "episodes.json"
  @marker "episodes.scope"
  @pending ".episodes.pending"
  @max_manifest 16 * 1024 * 1024
  @max_batch 512 * 1024
  @type t :: map() | nil

  @doc "Opens the scoped episode journal with a retention limit."
  @spec open(path :: Path.t() | nil, scope :: String.t(), limit :: pos_integer()) ::
          {:ok, t(), Catalog.t()} | {:error, term()}
  def open(nil, _, _), do: {:ok, nil, %Catalog{}}

  def open(path, scope, limit), do: open(path, scope, limit, :create)

  @doc "Opens an episode journal in the specified access mode."
  @spec open(
          path :: Path.t(),
          scope :: String.t(),
          limit :: pos_integer(),
          mode :: :create | :existing | :pins
        ) ::
          {:ok, t(), Catalog.t()} | {:error, term()}
  def open(path, scope, limit, mode) when is_binary(path) and path != "" do
    path = Path.expand(path)

    with true <- Disk.supported?(:os.type()) or {:error, :unsupported_platform},
         :ok <- Disk.private_directory(path),
         {:ok, lock} <- claim(path, mode) do
      journal = %{path: path, scope: Contract.sha256(scope), lock: lock, files: %{}}

      case recover(journal, limit, mode) do
        {:ok, _, _} = success ->
          success

        error ->
          close(journal)
          error
      end
    end
  end

  def open(_, _, _, _), do: {:error, :invalid_path}

  # A Local backend already owns its journal for the life of the server.
  # Short CLI snapshots can be cancelled while the host VM stays alive.
  defp claim(path, :create), do: Store.lock(JSONL.new(path), @lock)
  defp claim(path, _), do: Claim.acquire(path, @lock)

  @doc "Reads the journal generation used to detect stale state."
  @spec generation(journal :: t()) :: {:ok, String.t()} | :error
  def generation(journal) do
    with {:ok, bytes} <- read(journal, @manifest, @max_manifest),
         do: {:ok, Contract.sha256(bytes)}
  end

  @doc "Closes the episode journal."
  @spec close(journal :: t()) :: :ok
  def close(nil), do: :ok
  def close(%{lock: %{guard: _} = lock}), do: Claim.release(lock)
  def close(journal), do: Store.unlock(JSONL.new(journal.path), @lock, journal.lock)

  # Only an empty directory can start a collection. Never interpret an
  # unreadable manifest, an orphaned batch or a failed load as first use.
  defp recover(journal, limit, mode) do
    with :ok <- remove(Path.join(journal.path, @pending)),
         {:ok, files} <- File.ls(journal.path) do
      case List.delete(files, Path.basename(journal.lock.path)) do
        [] when mode == :create -> initialize(journal)
        entries -> load(journal, limit, entries, mode)
      end
    end
  end

  defp initialize(journal) do
    catalog = %Catalog{}

    with :ok <- publish(journal, catalog),
         :ok <- marker(journal),
         do: {:ok, journal, catalog}
  end

  # Even a fully pruned collection has cutoffs. Losing its manifest
  # cannot make it indistinguishable from a new empty directory.
  defp marker(%{scope: scope} = journal) do
    case File.lstat(Path.join(journal.path, @marker)) do
      {:error, :enoent} -> replace(journal, @marker, scope, 64)
      _ -> if read(journal, @marker, 64) == {:ok, scope}, do: :ok, else: :error
    end
  end

  defp load(journal, limit, entries, mode) do
    with {:ok, bytes} <- read(journal, @manifest, @max_manifest),
         {:ok, %{"version" => 1, "files" => files} = manifest} when is_map(files) <-
           JSON.decode(bytes),
         :ok <- Contract.verify_digest(manifest, "sha256"),
         true <- manifest["scope"] == journal.scope,
         true <- map_size(files) <= limit or {:error, :capacity},
         {:ok, records, hints} <- batches(journal, files),
         {:ok, catalog} <- restore(manifest, records, hints, limit, mode),
         :ok <- marker(journal),
         :ok <- cleanup(journal, entries, files) do
      {:ok, %{journal | files: files}, catalog}
    else
      {:error, :capacity} = error -> error
      _ -> {:error, :invalid_episode_journal}
    end
  end

  defp restore(manifest, records, hints, limit, mode) do
    floors = manifest["floors"]
    retired = MapSet.new(manifest["retired"], fn [id, revision] -> {id, revision} end)

    with true <- is_map(floors) and Enum.all?(floors, &floor?/1),
         true <- Enum.all?(retired, fn {id, rev} -> Event.id?(id) and Event.digest?(rev) end) do
      Catalog.restore(records, hints, floors, retired, limit, mode != :pins)
    end
  rescue
    # Checksummed documents from incompatible or broken writers still
    # have to form a valid catalog before any request can observe them.
    _ -> {:error, :invalid_episode_journal}
  end

  defp floor?({origin, n}), do: Event.id?(origin) and n in 0..9_223_372_036_854_775_807

  defp batches(journal, files) do
    Enum.reduce_while(files, {:ok, %{}, %{}}, fn {revision, hash}, {:ok, records, hints} ->
      case batch(journal, revision, hash) do
        {:ok, record, hint} ->
          {:cont, {:ok, Map.put(records, revision, record), put_hint(hints, revision, hint)}}

        _ ->
          {:halt, :error}
      end
    end)
  end

  defp put_hint(hints, _, nil), do: hints
  defp put_hint(hints, revision, hint), do: Map.put(hints, revision, hint)

  defp batch(journal, revision, hash) do
    with true <- Event.digest?(revision) and Event.digest?(hash),
         {:ok, bytes} <- read(journal, filename(hash), @max_batch),
         true <- Contract.sha256(bytes) == hash,
         {:ok, %{"record" => %{"revision" => ^revision} = record, "hint" => hint}} <-
           JSON.decode(bytes),
         true <- record["forgotten"] == true or Contract.verify_digest(record, "revision") == :ok,
         true <- valid_hint?(hint, revision) do
      {:ok, record, hint}
    end
  end

  defp valid_hint?(nil, _), do: true

  defp valid_hint?(%{"episode_revision" => revision} = hint, revision),
    do: Contract.verify_digest(hint, "revision") == :ok

  defp valid_hint?(_, _), do: false

  defp read(journal, name, limit) do
    path = Path.join(journal.path, name)

    with {:ok, info} <- :file.read_link_info(path, [:raw, time: :posix]),
         %File.Stat{type: :regular, links: 1, size: size, mode: mode} <-
           File.Stat.from_record(info),
         true <- size <= limit and Bitwise.band(mode, 0o077) == 0 do
      :file.read_file(path, [:raw])
    else
      _ -> :error
    end
  end

  @doc "Persists a catalog transition against its expected prior state."
  @spec commit(journal :: t(), old :: Catalog.t(), new :: Catalog.t()) ::
          {:ok, t()} | {:error, term()}
  def commit(nil, _, _), do: {:ok, nil}

  def commit(journal, old, new) do
    with {:ok, files} <- stage(journal, old, new) do
      next = %{journal | files: files}

      case publish(next, new) do
        :ok ->
          # The atomic rename is the commit point. Cleanup interrupted
          # on either side of it is retried on the next open.
          _ = cleanup(journal, names(journal.files), files)
          {:ok, next}

        error ->
          discard(journal, files, error)
      end
    end
  end

  defp discard(journal, files, error) do
    _ = cleanup(journal, names(files), journal.files)
    error
  end

  defp stage(journal, old, new) do
    Enum.reduce_while(new.records, {:ok, %{}}, fn {revision, record}, {:ok, files} ->
      hint = new.summaries[revision]

      if record == old.records[revision] and hint == old.summaries[revision] do
        {:cont, {:ok, Map.put(files, revision, Map.fetch!(journal.files, revision))}}
      else
        append(journal, files, record, hint)
      end
    end)
  end

  defp append(journal, files, record, hint) do
    bytes = JSON.encode!(%{"record" => record, "hint" => hint})
    hash = Contract.sha256(bytes)

    case replace(journal, filename(hash), bytes, @max_batch) do
      :ok -> {:cont, {:ok, Map.put(files, record["revision"], hash)}}
      error -> {:halt, discard(journal, files, error)}
    end
  end

  defp publish(journal, catalog) do
    manifest = %{
      "version" => 1,
      "scope" => journal.scope,
      "files" => journal.files,
      "floors" => catalog.floors,
      "retired" => Enum.sort(Enum.map(catalog.retired, &Tuple.to_list/1))
    }

    document = Map.put(manifest, "sha256", Contract.digest(manifest))
    replace(journal, @manifest, JSON.encode!(document), @max_manifest)
  end

  defp replace(journal, name, bytes, limit) do
    Disk.replace(Path.join(journal.path, @pending), Path.join(journal.path, name), bytes, limit)
  end

  defp names(files), do: Enum.map(Map.values(files), &filename/1)
  defp filename(hash), do: hash <> ".episode"

  defp cleanup(journal, entries, files) do
    active = MapSet.new([@manifest, @marker | names(files)])

    entries
    |> Enum.reject(&(MapSet.member?(active, &1) or JSONL.staged_lock?(journal.lock, &1)))
    |> Enum.reduce_while(:ok, fn name, _ ->
      with true <- Regex.match?(~r/\A[0-9a-f]{64}\.episode\z/, name),
           :ok <- remove(Path.join(journal.path, name)) do
        {:cont, :ok}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp remove(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end
end
