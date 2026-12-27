defmodule Lemieux.Memory.Promotion.Journal do
  @moduledoc false

  alias Lemieux.Contract
  alias Lemieux.Extensions.SourceMemory.Index.Disk
  alias Lemieux.Extensions.Workspace.Containment
  alias Lemieux.Store.JSONL.Claim

  @lock "promotion"
  @lock_attempts 20
  @max_bytes 2_097_152

  # Existence is explicit. A missing file on reopen might be the only
  # surviving distinction between a withdrawn link and an ordinary record.
  @doc "Opens the promotion journal and optionally initializes it."
  @spec open(policy :: map(), initialize :: boolean()) :: :ok | {:error, term()}
  def open(%{path: path} = policy, true) do
    with :ok <- safe(path),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.mkdir(path),
         :ok <- File.chmod(path, 0o700) do
      locked(policy, fn ->
        save(policy, %{"version" => 1, "scope" => policy.scope, "links" => %{}, "pending" => nil})
      end)
    else
      {:error, :eexist} -> {:error, :already_initialized}
      error -> error
    end
  end

  def open(policy, false), do: run(policy, fn _ -> :ok end)

  @doc "Runs a promotion operation against the journal document."
  @spec run(policy :: map(), operation :: (map() -> term())) :: term()
  def run(policy, operation) do
    locked(policy, fn ->
      with {:ok, doc} <- load(policy), do: operation.(doc)
    end)
  end

  defp safe(path) do
    if Disk.supported?(:os.type()) and Path.type(path) == :absolute and
         Containment.real_path(path) == path, do: :ok, else: {:error, :unsafe_memory_directory}
  end

  defp locked(%{path: path} = policy, operation) do
    with :ok <- safe(path),
         {:ok, %{type: :directory, mode: mode}} <- File.lstat(path),
         true <- Bitwise.band(mode, 0o077) == 0,
         {:ok, claim} <- acquire(path, @lock_attempts) do
      try do
        with :ok <- clear(staging(policy)), do: operation.()
      after
        Claim.release(claim)
      end
    else
      {:ok, _} -> {:error, :unsafe_memory_directory}
      false -> {:error, :unsafe_memory_directory}
      error -> error
    end
  end

  defp acquire(_path, 0), do: {:error, :busy}

  defp acquire(path, attempts) do
    case Claim.acquire(path, @lock) do
      {:error, {:locked, _owner}} ->
        Process.sleep(5)
        acquire(path, attempts - 1)

      result ->
        result
    end
  end

  defp clear(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      other -> other
    end
  end

  defp file(policy), do: Path.join(policy.path, "links.json")
  defp staging(policy), do: Path.join(policy.path, ".links.tmp")

  defp load(%{scope: scope} = policy) do
    path = file(policy)

    with {:ok, %{type: :regular, mode: mode, size: size}} <- File.lstat(path),
         true <- size <= @max_bytes and Bitwise.band(mode, 0o077) == 0,
         {:ok, bytes} <- File.read(path),
         {:ok, %{"version" => 1, "scope" => ^scope, "links" => links, "pending" => pending} = doc}
         when is_map(links) and map_size(links) <= 128 <- Contract.decode(bytes),
         :ok <- Contract.verify_digest(doc, "sha256"),
         true <- is_nil(pending) or match?(%{"key" => _, "before" => _, "link" => %{}}, pending) do
      {:ok, Map.delete(doc, "sha256")}
    else
      _ -> {:error, :invalid_promotion_journal}
    end
  end

  @doc "Saves the updated promotion document under the active policy."
  @spec save(policy :: map(), document :: map()) :: :ok | {:error, term()}
  def save(policy, document) do
    bytes = JSON.encode!(Map.put(document, "sha256", Contract.digest(document)))
    Disk.replace(staging(policy), file(policy), bytes, @max_bytes)
  end
end
