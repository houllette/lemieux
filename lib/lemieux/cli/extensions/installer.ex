defmodule Lemieux.CLI.Extensions.Installer do
  @moduledoc """
  Translates exact Hex selections into immutable directories.

  A config and its adjacent lock can be carried to another machine. A lock
  alone cannot put anything on the code path: only a user-approved sync can
  populate the personal cache. A failed sync may leave reusable objects in
  that cache but the current set changes only after a full preflight.
  """

  alias Lemieux.CLI.Extensions
  alias Lemieux.CLI.Extensions.{Archive, Cache, Package, Registry}

  @type result :: :ok | {:error, String.t()}
  @type installed :: %{String.t() => map()}

  @doc "The default config has extensions.lock. Named configs get separate locks."
  @spec lock_path(config :: Path.t()) :: Path.t()
  def lock_path(config) do
    if Path.basename(config) == "config.json",
      do: Path.join(Path.dirname(config), "extensions.lock"),
      else: config <> ".extensions.lock"
  end

  @doc false
  @spec pins(selections :: [term()]) :: [Package.pin()]
  def pins(selections), do: for(%{"hex" => _} = pin <- selections, do: pin)

  @doc "Read a configuration's exact receipts without loading code or contacting Hex."
  @spec receipts(config :: Path.t() | nil) :: {:ok, [map()]} | {:error, String.t()}
  def receipts(nil), do: {:ok, []}

  def receipts(config) do
    path = lock_path(config)

    with {:ok, %{type: :regular, size: n}} when n <= 1_048_576 <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, %{"schema_version" => 1, "packages" => records}} when is_list(records) <-
           JSON.decode(bytes),
         true <- Enum.all?(records, &valid_record?/1),
         true <- length(Enum.uniq_by(records, & &1["hex"])) == length(records) do
      {:ok, records}
    else
      {:error, :enoent} -> {:ok, []}
      _ -> {:error, "Invalid extension lock at #{path}. Restore a trusted copy before syncing."}
    end
  end

  defp valid_record?(
         %{"sha256" => sha, "bundle" => digest, "otp" => otp, "source" => source} = record
       )
       when is_binary(sha) and is_binary(digest) and is_binary(otp) and
              source in ["hexpm", "archive"] do
    map_size(record) == 7 and Package.valid?(identity(record)) and
      Package.versions?(record["requires"]) and
      Regex.match?(~r/\A[0-9]{1,5}\z/, otp) and
      Enum.all?([sha, digest], &Regex.match?(~r/\A[0-9a-f]{64}\z/, &1))
  end

  defp valid_record?(_), do: false

  defp identity(record), do: Map.take(record, ["hex", "version"])

  @doc "Offline resolution. No transcript or project file is an installation request."
  @spec resolve(config :: Path.t() | nil, pins :: [Package.pin()], root :: Path.t()) ::
          {:ok, installed()} | {:error, String.t()}
  def resolve(_, [], _), do: {:ok, %{}}

  def resolve(config, pins, root) do
    with {:ok, records} <- receipts(config),
         :ok <- same_set(pins, records) do
      verified(records, root)
    end
  end

  defp same_set(pins, records) do
    if Enum.map(records, &identity/1) == pins and
         Enum.all?(records, &(&1["otp"] == System.otp_release())) do
      :ok
    else
      {:error,
       "Extension pins or OTP version differ from the lock. Run lmx extension sync or start with --no-user-extensions."}
    end
  end

  defp verified(records, root) do
    Enum.reduce_while(records, {:ok, %{}}, fn record, {:ok, found} ->
      case Cache.verify(root, record["sha256"], record["bundle"]) do
        :ok -> {:cont, {:ok, Map.put(found, record["hex"], record)}}
        error -> {:halt, error}
      end
    end)
  end

  @doc false
  @spec pending?(pins :: [Package.pin()], records :: [map()], root :: Path.t()) :: boolean()
  def pending?(pins, records, root) do
    same_set(pins, records) != :ok or
      Enum.any?(records, fn record ->
        not File.dir?(Cache.directory(root, record["sha256"]))
      end)
  end

  @doc false
  @spec forget(config :: Path.t(), name :: String.t(), save :: (-> result())) :: result()
  def forget(config, name, save) do
    Cache.exclusive(lock_path(config), fn ->
      with {:ok, previous} <- receipts(config) do
        commit(config, previous, Enum.reject(previous, &(&1["hex"] == name)), save: save)
      end
    end)
  end

  @doc "Install a complete selection. With `:locked`, preserve all existing checksums."
  @spec sync(
          config :: Path.t(),
          selections :: [map() | String.t()],
          root :: Path.t(),
          opts :: keyword()
        ) :: result()
  def sync(config, selections, root, opts \\ []) do
    pins = pins(selections)
    review = Keyword.get(opts, :review, fn -> :ok end)

    # Determine every source before asking for consent. A missing private
    # archive anywhere in the list must stop even the first public fetch.
    # Do not hold a filesystem lock while a person considers the prompt.
    with true <- Enum.all?(pins, &Package.valid?/1),
         {:ok, previous} <- receipts(config),
         :ok <- lock_policy(pins, previous, opts),
         {:ok, plan} <- plan(pins, previous, root, opts),
         :ok <- review.() do
      Cache.exclusive(lock_path(config), fn ->
        sync_locked(config, previous, plan, selections, root, opts)
      end)
    else
      false -> {:error, "Expected exact extension versions."}
      error -> error
    end
  end

  defp sync_locked(config, previous, plan, selections, root, opts) do
    with :ok <- unchanged_lock(config, previous),
         {:ok, records} <- stage(plan, root, opts),
         {:ok, installed} <- verified(records, root),
         :ok <-
           Extensions.preflight(Enum.map(selections, &Extensions.selection/1), root, installed),
         :ok <- unchanged_lock(config, previous) do
      commit(config, previous, records, opts)
    end
  end

  defp unchanged_lock(config, previous) do
    case receipts(config) do
      {:ok, ^previous} ->
        :ok

      {:ok, _} ->
        {:error, "Extension lock changed during review. Check the current pins and retry."}

      error ->
        error
    end
  end

  defp lock_policy(pins, previous, opts) do
    cond do
      opts[:archive] && length(pins) != 1 && is_nil(opts[:target]) && !File.dir?(opts[:archive]) ->
        {:error, "Use --archive DIR for multiple pins or choose one with add or update."}

      opts[:locked] ->
        same_set(pins, previous)

      true ->
        :ok
    end
  end

  defp plan(pins, previous, root, opts) do
    by_name = Map.new(previous, &{&1["hex"], &1})
    jobs = Enum.map(pins, &source(&1, by_name[&1["hex"]], root, opts))

    case List.keyfind(jobs, :missing, 0) do
      nil ->
        {:ok, jobs}

      {:missing, pin} ->
        {:error,
         "Restore #{pin["hex"]}@#{pin["version"]} with lmx extension sync --archive DIR containing #{pin["hex"]}-#{pin["version"]}.tar, or start with --no-user-extensions."}
    end
  end

  defp source(pin, prior, root, opts) do
    old = if prior && identity(prior) == pin, do: prior
    archive = local_archive(pin, opts)

    cond do
      archive -> {:fetch, pin, old, archive}
      cached?(old, root) -> {:cached, old}
      opts[:archive] || from_archive?(prior, old, pin, opts) -> {:missing, pin}
      true -> {:fetch, pin, old, nil}
    end
  end

  defp stage(jobs, root, opts) do
    Enum.reduce_while(jobs, {:ok, []}, fn job, {:ok, records} ->
      case prepare(job, root, opts) do
        {:ok, record} -> {:cont, {:ok, records ++ [record]}}
        error -> {:halt, error}
      end
    end)
  end

  defp prepare({:cached, record}, _, _), do: {:ok, record}

  defp prepare({:fetch, pin, old, archive}, root, opts),
    do: install(pin, old, root, archive, opts)

  # Editing the version in config cannot authorize sending a private name
  # to Hex. To switch sources, request a different release explicitly with
  # `update NAME@VERSION`. The same version keeps its original checksum.
  defp from_archive?(%{"source" => "archive"}, old, pin, opts),
    do: not is_nil(old) or opts[:target] != pin["hex"]

  defp from_archive?(_, _, _, _), do: false

  defp local_archive(pin, opts) do
    file = opts[:archive]

    cond do
      is_nil(file) or opts[:target] not in [nil, pin["hex"]] ->
        nil

      not File.dir?(file) ->
        file

      true ->
        path = Path.join(file, "#{pin["hex"]}-#{pin["version"]}.tar")
        if File.exists?(path) or opts[:target] == pin["hex"], do: path
    end
  end

  defp install(pin, old, root, archive, opts) do
    with {:ok, bytes, sha} <- fetch(pin, archive, root, opts),
         :ok <- unchanged(old, sha),
         {:ok, receipt} <- Archive.install(pin, root, bytes, sha) do
      source =
        cond do
          old -> old["source"]
          archive -> "archive"
          true -> "hexpm"
        end

      {:ok, Map.put(receipt, "source", source)}
    end
  end

  defp cached?(nil, _), do: false

  # This is only a download decision. verified/2 checks the bytes of
  # *all* records under the lock, including warm entries, before activation.
  defp cached?(record, root) do
    record["otp"] == System.otp_release() and File.dir?(Cache.directory(root, record["sha256"]))
  end

  defp unchanged(nil, _), do: :ok
  defp unchanged(%{"sha256" => sha}, sha), do: :ok

  defp unchanged(_, _),
    do:
      {:error, "The archive checksum changed for a locked version. Restore the original package."}

  defp fetch(pin, nil, root, opts) do
    source = Keyword.get(opts, :package_source, &Registry.fetch(&1, root))
    source.(pin)
  end

  defp fetch(_, archive, _, _), do: Archive.read(archive)

  defp commit(config, previous, records, opts) do
    path = lock_path(config)
    save_config = Keyword.get(opts, :save, fn -> :ok end)

    cond do
      opts[:locked] ->
        same_bytes(previous, records)

      records == previous ->
        save_config.()

      true ->
        # A failed first installation must not manufacture an empty lock.
        original = if File.exists?(path), do: previous

        with :ok <- write_lock(path, records) do
          finish(save_config.(), path, original)
        end
    end
  end

  defp finish(:ok, _, _), do: :ok

  defp finish(error, path, nil) do
    case File.rm(path) do
      :ok -> error
      {:error, :enoent} -> error
      _ -> {:error, "Config update failed and the new lock at #{path} could not be removed."}
    end
  end

  defp finish(error, path, previous) do
    with :ok <- write_lock(path, previous), do: error
  end

  defp same_bytes(previous, records) do
    if previous == records,
      do: :ok,
      else: {:error, "The restored extension bundle does not match the lock."}
  end

  defp write_lock(path, records),
    do: Cache.write(path, %{"schema_version" => 1, "packages" => records})
end
