defmodule Lemieux.Extensions.AgentMemory.Storage.Project do
  @moduledoc false
  alias Lemieux.Contract
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Extensions.Workspace.Containment
  alias Lemieux.Store.JSONL.Claim

  @limit 128
  @max_bytes 16_384
  @file_name ~r/\A[0-9a-f]{64}\.json\z/
  @lock "agent-memory"
  @floor ".source-cutoff"

  @doc "Returns the project store's size limit."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc "Compacts or drops project memory records to enforce the storage limit."
  @spec prune(directory :: Path.t(), compact :: (map(), integer() -> map() | nil)) ::
          :ok | {:error, term()}
  def prune(dir, compact) do
    with :ok <- directory(dir, true), do: locked(dir, fn -> prune_locked(dir, compact) end)
  end

  # Publish the cutoff first. A process interrupted partway through can
  # leave extra tombstones, but cannot allow delayed sources back in.
  defp prune_locked(dir, compact) do
    with {:ok, files} <- names(dir),
         {:ok, slots} <- read_slots(dir, files),
         {:ok, previous} <- read_cutoff(dir),
         cutoff = max(previous, System.os_time(:microsecond)),
         :ok <- replace(dir, @floor, nil, %{"active" => nil, "retired" => [], "floor" => cutoff}) do
      prune_files(dir, Enum.zip(files, slots), compact, cutoff)
    end
  end

  defp prune_files(dir, files, compact, cutoff) do
    Enum.reduce_while(files, :ok, fn {file, slot}, :ok ->
      case prune_slot(dir, file, slot, compact.(slot, cutoff)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp prune_slot(dir, file, _slot, nil), do: File.rm(Path.join(dir, file))
  defp prune_slot(dir, file, slot, kept), do: replace(dir, file, slot, kept)

  defp read_cutoff(dir) do
    case read_slot(dir, @floor) do
      {:ok, nil} -> {:ok, 0}
      {:ok, %{"floor" => floor}} when is_integer(floor) and floor > 0 -> {:ok, floor}
      _ -> {:error, :invalid_document}
    end
  end

  @doc false
  @spec read(directory :: Path.t(), key :: String.t()) :: {:ok, map() | nil} | {:error, term()}
  def read(dir, key) do
    with :ok <- directory(dir, false), do: read_slot(dir, filename(key))
  end

  @doc false
  @spec read_many(directory :: Path.t(), keys :: [String.t()]) ::
          {:ok, [map() | nil]} | {:error, term()}
  def read_many(dir, keys) do
    with :ok <- directory(dir, false),
         do: locked(dir, fn -> read_slots(dir, Enum.map(keys, &filename/1)) end)
  end

  @doc false
  @spec list(directory :: Path.t()) :: {:ok, [map()]} | {:error, term()}
  def list(dir) do
    case directory(dir, false) do
      :ok -> locked(dir, fn -> all_slots(dir) end)
      {:error, :enoent} -> {:ok, []}
      error -> error
    end
  end

  @doc false
  @spec all_slots(directory :: Path.t()) :: {:ok, [map()]} | {:error, term()}
  def all_slots(dir) do
    with {:ok, names} <- names(dir), do: inventory(dir, names)
  end

  # Reading many independent files serially blocks the lock holder on
  # two filesystem round trips per key. Keep a small bounded fan-out
  # under the same lock. No callbacks or writes run in these tasks.
  defp inventory(dir, files) when length(files) >= 32 do
    files
    |> Enum.chunk_every(16)
    |> Enum.map(fn batch -> Task.async(fn -> read_slots(dir, batch) end) end)
    |> Task.await_many(:infinity)
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, slots}, {:ok, acc} -> {:cont, {:ok, acc ++ slots}}
      error, _ -> {:halt, error}
    end)
  end

  defp inventory(dir, files), do: read_slots(dir, files)

  @doc false
  @spec update(
          directory :: Path.t(),
          key :: String.t(),
          create? :: boolean(),
          change :: (map() | nil, integer() -> term())
        ) :: term()
  def update(dir, key, create?, change) do
    case directory(dir, create?) do
      :ok -> locked(dir, fn -> change_slot(dir, filename(key), change) end)
      {:error, :enoent} -> {:error, :not_found}
      error -> error
    end
  end

  defp change_slot(dir, file, change) do
    with {:ok, before} <- read_slot(dir, file),
         {:ok, cutoff} <- read_cutoff(dir),
         {:ok, after_slot, reply} <- change.(before, cutoff),
         :ok <- room(dir, before),
         :ok <- replace(dir, file, before, after_slot),
         do: reply
  end

  defp filename(key), do: Contract.sha256(key) <> ".json"

  @doc false
  @spec directory(directory :: Path.t(), create? :: boolean()) :: :ok | {:error, term()}
  def directory(dir, create?) when is_binary(dir) and byte_size(dir) > 0 do
    cond do
      not Index.disk_supported?() ->
        {:error, :unsupported_platform}

      Path.type(dir) != :absolute or Containment.real_path(dir) != dir ->
        {:error, :unsafe_memory_directory}

      true ->
        dir |> File.lstat() |> check_directory(dir, create?)
    end
  end

  def directory(_dir, _create?), do: {:error, :unsafe_memory_directory}

  defp check_directory({:ok, %{type: :directory, mode: mode}}, _dir, _create?) do
    if Bitwise.band(mode, 0o077) == 0, do: :ok, else: {:error, :private_directory_required}
  end

  defp check_directory({:error, :enoent}, dir, true), do: initialize_directory(dir)
  defp check_directory({:error, reason}, _dir, _create?), do: {:error, reason}
  defp check_directory(_other, _dir, _create?), do: {:error, :unsafe_memory_directory}

  @doc "Publishes a private store after directory/2 has checked the path and found it absent."
  @spec initialize_directory(directory :: Path.t()) :: :ok | {:error, term()}
  def initialize_directory(dir) do
    # Publish an already-private directory. A simultaneous first write in
    # another VM must never see an empty, umask-created 0755 directory
    # between mkdir and chmod and mistake it for a shared store.
    temp = dir <> ".init-" <> Lemieux.ID.generate()

    with :ok <- File.mkdir_p(Path.dirname(dir)), :ok <- File.mkdir(temp) do
      try do
        with :ok <- File.chmod(temp, 0o700), do: publish_directory(temp, dir)
      after
        File.rmdir(temp)
      end
    end
  end

  defp publish_directory(temp, dir) do
    case File.rename(temp, dir) do
      :ok -> :ok
      {:error, reason} when reason in [:eexist, :enotempty] -> directory(dir, false)
      error -> error
    end
  end

  # The stock transcript lock records the local VM owner, so killing a VM
  # during a write cannot strand a project. Hold it only for one operation.
  @doc false
  @spec locked(directory :: Path.t(), fun :: (-> term())) :: term()
  def locked(dir, fun) do
    case claim(dir, 20) do
      {:ok, token} ->
        try do
          fun.()
        after
          Claim.release(token)
        end

      error ->
        error
    end
  end

  defp claim(_dir, 0), do: {:error, :busy}

  defp claim(dir, attempts) do
    case Claim.acquire(dir, @lock) do
      {:error, {:locked, _owner}} ->
        Process.sleep(5)
        claim(dir, attempts - 1)

      result ->
        result
    end
  end

  defp names(dir) do
    with {:ok, names} <- File.ls(dir) do
      rows = Enum.filter(names, &Regex.match?(@file_name, &1))
      if length(rows) <= @limit, do: {:ok, rows}, else: {:error, :capacity}
    end
  end

  defp room(_dir, %{}), do: :ok

  defp room(dir, nil) do
    with {:ok, files} <- names(dir) do
      if length(files) < @limit, do: :ok, else: {:error, :capacity}
    end
  end

  defp read_slots(dir, files) do
    files
    |> Enum.reduce_while({:ok, []}, fn file, {:ok, acc} ->
      case read_slot(dir, file) do
        {:ok, slot} -> {:cont, {:ok, [slot | acc]}}
        error -> {:halt, error}
      end
    end)
    |> then(fn
      {:ok, slots} -> {:ok, Enum.reverse(slots)}
      error -> error
    end)
  end

  defp read_slot(dir, file) do
    path = Path.join(dir, file)

    with {:ok, info} <- :file.read_link_info(path, [:raw, time: :posix]),
         %File.Stat{type: :regular, size: size, mode: mode} when size <= @max_bytes <-
           File.Stat.from_record(info),
         true <- Bitwise.band(mode, 0o077) == 0,
         {:ok, bytes} <- :file.read_file(path, [:raw]),
         {:ok,
          %{
            "version" => 1,
            "file" => ^file,
            "slot" => %{"retired" => retired, "active" => active} = slot
          } = data} <- Contract.decode(bytes),
         :ok <- Contract.verify_digest(data, "sha256"),
         true <-
           is_list(retired) and
             (is_nil(active) or
                (is_map(active) and is_binary(active["key"]) and filename(active["key"]) == file)) do
      {:ok, slot}
    else
      {:error, :enoent} -> {:ok, nil}
      _invalid -> {:error, :invalid_document}
    end
  end

  defp replace(_dir, _name, same, same), do: :ok

  defp replace(dir, name, _before, slot) do
    data = %{"version" => 1, "file" => name, "slot" => slot}
    bytes = JSON.encode!(Map.put(data, "sha256", Contract.digest(data)))
    # A fixed pending file is private to the locked writer. Remove a killed
    # predecessor's leftover before writing, including on a forget operation.
    pending = Path.join(dir, ".memory-pending")

    with :ok <- clear_pending(pending),
         {:ok, io} <- File.open(pending, [:write, :binary, :exclusive]) do
      try do
        with :ok <- File.chmod(pending, 0o600),
             :ok <- IO.binwrite(io, bytes),
             :ok <- :file.sync(io) do
          File.rename(pending, Path.join(dir, name))
        end
      after
        File.close(io)
        File.rm(pending)
      end
    end
  end

  defp clear_pending(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end
end
