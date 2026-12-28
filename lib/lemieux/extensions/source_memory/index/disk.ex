defmodule Lemieux.Extensions.SourceMemory.Index.Disk do
  @moduledoc false

  alias Lemieux.{Contract, Store}
  alias Lemieux.Store.JSONL

  @lock_id "source-memory"
  @type t :: {Path.t(), map()} | nil

  # Win32's OTP mode bits cannot establish private ACLs, and OTP replaces
  # an existing rename destination in multiple steps there. A killed writer
  # could leave an acknowledged decision or its later withdrawal missing.
  @doc "Checks whether the platform supports the disk index."
  @spec supported?(os :: {atom(), atom()}) :: boolean()
  def supported?({:unix, _}), do: true
  def supported?(_os), do: false

  @doc "Opens a size-bounded index and reads its existing rows."
  @spec open(path :: Path.t() | nil, limit :: pos_integer()) ::
          {:ok, t(), [map()]} | {:error, term()}
  def open(nil, _limit), do: {:ok, nil, []}

  def open(path, limit) when is_binary(path) and path != "" do
    if supported?(:os.type()),
      do: open_directory(Path.expand(path), limit),
      else: {:error, :unsupported_platform}
  end

  def open(_path, _limit), do: {:error, :invalid_path}

  defp open_directory(path, limit) do
    with :ok <- private_directory(path),
         {:ok, lock} <- Store.lock(JSONL.new(path), @lock_id) do
      case load(path, limit) do
        {:ok, rows} ->
          {:ok, {path, lock}, rows}

        error ->
          close({path, lock})
          error
      end
    end
  end

  @doc "Releases the open index resources."
  @spec close(disk :: t()) :: :ok
  def close(nil), do: :ok
  def close({path, lock}), do: Store.unlock(JSONL.new(path), @lock_id, lock)

  @doc "Persists the supplied index rows."
  @spec write(disk :: t(), rows :: [map()]) :: :ok | {:error, term()}
  def write(nil, _row), do: :ok

  def write({path, _lock}, [first | rest]) do
    row = if rest == [], do: first, else: Map.put(first, "additional", rest)
    target = Path.join(path, filename(row))
    # The directory has one writer. A killed writer may leave this file;
    # startup removes it before admitting any reads (including forget).
    pending = Path.join(path, ".source-memory.pending")
    document = %{"version" => 1, "row" => row, "sha256" => Contract.digest(row)}

    bytes = JSON.encode!(document)

    replace(pending, target, bytes, 65_536)
  end

  @doc "Replaces the target through a pending file within the specified size bound."
  @spec replace(
          pending :: Path.t(),
          target :: Path.t(),
          bytes :: binary(),
          limit :: pos_integer()
        ) ::
          :ok | {:error, term()}
  def replace(pending, target, bytes, limit) do
    with :ok <- capacity(byte_size(bytes), limit),
         :ok <- File.write(pending, "", [:exclusive]) do
      try do
        with :ok <- File.chmod(pending, 0o600),
             :ok <- File.write(pending, bytes, [:sync]) do
          File.rename(pending, target)
        end
      after
        File.rm(pending)
      end
    end
  end

  defp capacity(size, limit), do: if(size <= limit, do: :ok, else: {:error, :capacity})

  defp filename(row) do
    id = JSON.encode!([row["scope"], row["entry_id"]])
    Contract.sha256(id) <> ".json"
  end

  # This directory is host-owned and dedicated to memory. Refuse an existing
  # shared directory instead of silently changing permissions on it.
  @doc "Ensures the index directory is private."
  @spec private_directory(path :: Path.t()) :: :ok | {:error, term()}
  def private_directory(path) do
    with :ok <- File.mkdir_p(Path.dirname(path)) do
      case File.mkdir(path) do
        :ok -> File.chmod(path, 0o700)
        {:error, :eexist} -> check_directory(path)
        error -> error
      end
    end
  end

  defp check_directory(path) do
    with {:ok, %{type: :directory, mode: mode}} <- File.lstat(path),
         true <- Bitwise.band(mode, 0o077) == 0 do
      :ok
    else
      _ -> {:error, :private_directory_required}
    end
  end

  defp load(path, limit) do
    with :ok <- remove(Path.join(path, ".source-memory.pending")),
         {:ok, files} <- File.ls(path) do
      rows = Enum.filter(files, &String.ends_with?(&1, ".json"))

      with :ok <- capacity(length(rows), limit),
           {:ok, claims} <- read_files(rows, path),
           :ok <- capacity(length(claims), limit),
           do: {:ok, claims}
    end
  end

  @doc "Removes a file if present and propagates failures other than a missing file."
  @spec remove(path :: Path.t()) :: :ok | {:error, File.posix()}
  def remove(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  defp read_files(files, path) do
    Enum.reduce_while(files, {:ok, []}, fn file, {:ok, rows} ->
      case read(path, file) do
        {:ok, batch} -> {:cont, {:ok, batch ++ rows}}
        error -> {:halt, error}
      end
    end)
  end

  defp read(path, file) do
    source = Path.join(path, file)

    with {:ok, %{type: :regular, size: size}} when size <= 65_536 <- File.lstat(source),
         {:ok, bytes} <- File.read(source),
         {:ok, %{"version" => 1, "row" => row, "sha256" => sha}} when is_map(row) <-
           JSON.decode(bytes),
         true <- sha == Contract.digest(row) and file == filename(row),
         {remaining, first} = Map.pop(row, "additional", []),
         true <- is_list(remaining) and length(remaining) < 8,
         true <- Enum.all?(remaining, &(is_map(&1) and filename(&1) == file)) do
      {:ok, [first | remaining]}
    else
      _invalid -> {:error, {:invalid_source_document, file}}
    end
  end
end
