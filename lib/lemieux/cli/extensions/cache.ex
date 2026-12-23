defmodule Lemieux.CLI.Extensions.Cache do
  @moduledoc false
  alias Lemieux.CLI.Logs
  alias Lemieux.Contract

  @type files :: [{String.t(), binary()}]

  @doc "Returns the private package cache under an extension root."
  @spec home(root :: Path.t()) :: Path.t()
  def home(root), do: Path.join(root, ".hex")

  @doc "Creates the private directories needed for cached extensions."
  @spec prepare(root :: Path.t()) :: :ok | {:error, String.t()}
  def prepare(root) do
    with :ok <- Logs.mkdir_private(home(root)),
         :ok <- real_directory(home(root)) do
      :ok
    else
      _ -> {:error, "Use a real, writable directory for the extension cache."}
    end
  end

  # Two processes must not overwrite each other's newer lock or registry
  # key list. Readers see only complete, atomically renamed files.
  @doc "Runs a cache operation under the lock for its path."
  @spec exclusive(path :: Path.t(), fun :: (-> result)) :: result | {:error, String.t()}
        when result: term()
  def exclusive(path, fun) do
    guard = path <> ".sync"

    with :ok <- Logs.mkdir_private(Path.dirname(path)),
         :ok <- File.mkdir(guard) do
      try do
        fun.()
      after
        File.rmdir(guard)
      end
    else
      _ ->
        {:error,
         "Cannot acquire #{guard}. Wait for the other sync. After a crash, remove the empty guard directory."}
    end
  end

  @doc "Replaces a cache record through a temporary file."
  @spec write(path :: Path.t(), record :: map()) :: :ok | {:error, String.t()}
  def write(path, record) do
    temp = path <> temporary_suffix()

    try do
      with :ok <- Logs.mkdir_private(Path.dirname(path)),
           :ok <- File.write(temp, JSON.encode!(record) <> "\n", [:exclusive]),
           :ok <- File.chmod(temp, 0o600),
           :ok <- File.rename(temp, path) do
        :ok
      else
        _ -> {:error, "Could not write #{path}."}
      end
    after
      File.rm(temp)
    end
  end

  # Use a fixed, one-component cache key. Never concatenate names, versions
  # or paths supplied by an archive or lock into a filesystem destination.
  @doc "Locates the cache entry for a package digest."
  @spec directory(root :: Path.t(), sha :: String.t()) :: Path.t()
  def directory(root, sha),
    do: Path.join(home(root), Contract.sha256([sha, ":", System.otp_release()]))

  @doc "Stores package files and returns their content identity."
  @spec store(root :: Path.t(), sha :: String.t(), files :: files()) ::
          {:ok, String.t()} | {:error, String.t()}
  def store(root, sha, files) do
    target = directory(root, sha)
    stage = target <> temporary_suffix()
    hash = digest(files)

    with :ok <- portable(files),
         :ok <- prepare(root),
         :ok <- stage_files(stage, files, target),
         :ok <- verify(root, sha, hash) do
      {:ok, hash}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "Could not install to the personal extension cache."}
    end
  end

  # Reject case aliases even on case-sensitive hosts. The same lock must
  # identify the same paths on Linux, macOS and Windows.
  defp portable(files) do
    paths = Enum.map(files, &elem(&1, 0))

    cond do
      not Enum.all?(paths, &portable_path?/1) ->
        {:error, "Unsafe path or native code in extension bundle."}

      length(Enum.uniq_by(paths, &String.downcase/1)) != length(paths) ->
        {:error, "Conflicting paths in extension bundle."}

      true ->
        :ok
    end
  end

  defp portable_path?(path) do
    parts = String.split(path, "/")

    length(parts) <= 32 and Enum.all?(parts, &portable_segment?/1) and
      not Regex.match?(~r/\.(so(\.[0-9.]+)?|dll|dylib|exe|bat|cmd|com)\z/i, path)
  end

  defp portable_segment?(name) do
    Regex.match?(~r/\A[a-zA-Z0-9_][a-zA-Z0-9_.@+-]*\z/, name) and
      not String.ends_with?(name, ".") and
      not Regex.match?(~r/\A(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|\z)/i, name)
  end

  defp stage_files(stage, files, target) do
    with :ok <- File.mkdir(stage) do
      try do
        with :ok <- Enum.reduce_while(files, :ok, &put_file(&1, &2, stage)) do
          case File.rename(stage, target) do
            :ok ->
              :ok

            # Another sync may have installed it first. Recheck all bytes.
            {:error, reason} when reason in [:eexist, :enotempty, :eacces] ->
              real_directory(target)

            error ->
              error
          end
        end
      after
        File.rm_rf(stage)
      end
    end
  end

  defp put_file({path, bytes}, :ok, stage) do
    destination = Path.join(stage, path)

    with :ok <- File.mkdir_p(Path.dirname(destination)),
         :ok <- File.write(destination, bytes, [:exclusive]) do
      {:cont, :ok}
    else
      error -> {:halt, error}
    end
  end

  @doc "Checks cached files against their expected content identity."
  @spec verify(root :: Path.t(), sha :: String.t(), expected :: String.t()) ::
          :ok | {:error, String.t()}
  def verify(root, sha, expected) do
    target = directory(root, sha)

    with :ok <- real_directory(home(root)),
         :ok <- real_directory(target),
         {:ok, files} <- read_files(target, "", []),
         true <- digest(files) == expected do
      :ok
    else
      _ ->
        {:error,
         "Extension cache integrity check failed at #{target}. Move that directory aside and run lmx extension sync --locked."}
    end
  end

  defp real_directory(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} -> :ok
      _ -> {:error, :enotdir}
    end
  end

  defp read_files(root, relative, acc) do
    with {:ok, entries} <- File.ls(Path.join(root, relative)) do
      Enum.reduce_while(entries, {:ok, acc}, &accumulate(&1, &2, root, relative))
    end
  end

  defp accumulate(entry, {:ok, files}, root, relative) do
    path = if relative == "", do: entry, else: Path.join(relative, entry)

    with true <- portable_path?(path),
         {:ok, updated} <- read_entry(root, path, files) do
      {:cont, {:ok, updated}}
    else
      _ -> {:halt, {:error, :invalid_file}}
    end
  end

  defp read_entry(root, path, files) do
    absolute = Path.join(root, path)

    case File.lstat(absolute) do
      {:ok, %{type: :directory}} ->
        read_files(root, path, files)

      {:ok, %{type: :regular, size: size}} when size <= 128 * 1024 * 1024 ->
        with {:ok, bytes} <- File.read(absolute), do: {:ok, [{path, bytes} | files]}

      _ ->
        {:error, :invalid_file}
    end
  end

  defp digest(files) do
    files
    |> Enum.map(fn {path, bytes} -> [path, Contract.sha256(bytes)] end)
    |> Enum.sort()
    |> JSON.encode!()
    |> Contract.sha256()
  end

  defp temporary_suffix,
    do: "." <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
end
