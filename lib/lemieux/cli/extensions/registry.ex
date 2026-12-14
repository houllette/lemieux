defmodule Lemieux.CLI.Extensions.Registry do
  @moduledoc """
  Reads public Hex releases using the same signed registry as Mix.

  The trust roots come from hex_core. Preserve the verified key lists across
  invocations so a registry rollback cannot be mistaken for a first visit.
  Only an explicit install or update uses this client. Startup, inspection
  and resume require neither a network connection nor a Hex token.
  """

  alias Lemieux.CLI.Extensions.{Cache, Package}

  @type fetched :: {:ok, binary(), String.t()} | {:error, String.t()}

  # Only a host can provide the test transport and its public roots. No
  # config file, package manifest or lock supplies verification settings.
  @transport %{
    http_adapter: {:hex_http_httpc, %{http_options: [connect_timeout: 5_000, timeout: 20_000]}}
  }

  @doc false
  @spec fetch(pin :: Package.pin(), root :: Path.t(), transport :: map()) :: fetched()
  def fetch(%{"hex" => name, "version" => version}, root, transport \\ @transport) do
    with {:ok, repo} <- client(:hex_repo),
         {:ok, config, releases} <- releases(name, root, transport),
         {:ok, checksum} <- checksum(releases, version),
         {:ok, {200, _, tar}} <- repo.get_tarball(config, name, version) do
      {:ok, tar, Base.encode16(checksum, case: :lower)}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "Could not download #{name}@#{version} from Hex."}
    end
  rescue
    _ -> {:error, "Could not read the Hex response for #{name}@#{version}."}
  end

  @doc false
  @spec latest(name :: String.t(), root :: Path.t(), transport :: map()) ::
          {:ok, String.t()} | {:error, String.t()}
  def latest(name, root, transport \\ @transport) do
    with {:ok, _, releases} <- releases(name, root, transport) do
      newest =
        releases
        |> Enum.filter(&available?/1)
        |> Enum.map(& &1.version)
        |> Enum.filter(&match?({:ok, %Version{pre: []}}, Version.parse(&1)))
        |> Enum.max(Version, fn -> nil end)

      if newest, do: {:ok, newest}, else: {:error, "No stable release of #{name} is available."}
    end
  rescue
    _ -> {:error, "Could not read releases for #{name} from Hex."}
  end

  defp releases(name, root, transport) do
    with {:ok, core} <- client(:hex_core), {:ok, repo} <- client(:hex_repo) do
      config =
        Map.merge(core.default_config(), Map.take(transport, [:repo_root_keys, :http_adapter]))

      lookup(name, root, config, repo)
    end
  end

  defp lookup(name, root, defaults, repo) do
    file = Path.join(Cache.home(root), "keys.json")

    with :ok <- Cache.prepare(root) do
      Cache.exclusive(file, fn -> verified_package(name, file, defaults, repo) end)
    end
  end

  defp verified_package(name, file, defaults, repo) do
    config = %{
      defaults
      | repo_key_lists: stored_keys(file),
        repo_verify: true,
        repo_verify_origin: true
    }

    with {:ok, keys, _} <- repo.update_key_lists(config),
         :ok <-
           Cache.write(file, Map.new(keys, fn {k, v} -> {to_string(k), Base.encode64(v)} end)),
         verified = %{config | repo_key_lists: keys},
         {:ok, {200, _, %{name: ^name, repository: "hexpm", releases: releases}}} <-
           repo.get_package(verified, name) do
      {:ok, verified, releases}
    else
      {:ok, {404, _, _}} ->
        {:error, "Hex has no package named #{name}."}

      _ ->
        {:error,
         "Could not verify the signed Hex registry for #{name}. Check connectivity and system time."}
    end
  end

  defp stored_keys(file) do
    case File.lstat(file) do
      {:error, :enoent} ->
        :undefined

      {:ok, %{type: :regular, size: size}} when size <= 1_048_576 ->
        {:ok, data} = File.read(file)
        %{"intermediate" => i, "signing" => s} = JSON.decode!(data)
        %{intermediate: Base.decode64!(i), signing: Base.decode64!(s)}
    end
  end

  @doc false
  @spec unpack(tar :: binary()) :: {:ok, map()} | {:error, String.t()}
  def unpack(tar) do
    with {:ok, reader} <- client(:hex_tarball),
         {:ok, unpacked} <- reader.unpack(tar, :memory) do
      {:ok, unpacked}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "Invalid Hex archive."}
    end
  rescue
    _ -> {:error, "Invalid Hex archive."}
  end

  # Embedded consumers need no registry dependency. Resolve the public
  # hex_core modules at the CLI boundary, when installation was requested.
  defp client(module) do
    case Code.ensure_loaded(module) do
      {:module, loaded} -> {:ok, loaded}
      _ -> {:error, "Use the installed lmx or add the optional hex_core dependency."}
    end
  end

  @doc false
  @spec checksum(releases :: [map()], version :: String.t()) ::
          {:ok, binary()} | {:error, String.t()}
  def checksum(releases, version) do
    case Enum.find(releases, &(&1.version == version)) do
      %{outer_checksum: <<_::256>> = digest} = release ->
        if available?(release),
          do: {:ok, digest},
          else: {:error, "Hex release #{version} is retired or has a security advisory."}

      _ ->
        {:error, "No verified Hex release at version #{version}."}
    end
  end

  defp available?(release) do
    is_nil(Map.get(release, :retired)) and Map.get(release, :advisory_indexes, []) == []
  end
end
