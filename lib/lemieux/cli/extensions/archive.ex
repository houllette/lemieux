defmodule Lemieux.CLI.Extensions.Archive do
  @moduledoc false

  alias Lemieux.CLI.Extensions.{Cache, Package, Registry}
  alias Lemieux.Contract

  @max_bytes 16 * 1024 * 1024

  @doc "Reads a bounded local package archive for installation."
  @spec read(file :: Path.t()) :: Registry.fetched()
  def read(file) do
    with {:ok, %{type: :regular, size: size}} when size <= @max_bytes <- File.lstat(file),
         {:ok, tar} <- File.read(file) do
      {:ok, tar, Contract.sha256(tar)}
    else
      _ -> {:error, "Choose a regular Hex archive of at most 16 MiB."}
    end
  end

  @doc "Validates and unpacks a pinned extension archive into the package cache."
  @spec install(pin :: Package.pin(), root :: Path.t(), tar :: binary(), checksum :: String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def install(%{"hex" => name, "version" => version} = pin, root, tar, checksum) do
    with true <- byte_size(tar) <= @max_bytes and Contract.sha256(tar) == checksum,
         {:ok, contents} <- Registry.unpack(tar),
         %{"name" => ^name, "version" => ^version} <- contents.metadata,
         {:ok, files, manifest} <- bundle(contents.contents),
         :ok <- Package.compatible(manifest, pin),
         :ok <- files_match(files, manifest),
         {:ok, tree} <- Cache.store(root, checksum, files) do
      {:ok,
       Map.merge(pin, %{
         "sha256" => checksum,
         "bundle" => tree,
         "otp" => System.otp_release(),
         "requires" => manifest["package"]["requires"]
       })}
    else
      false -> {:error, "Hex archive size or checksum mismatch for #{name}@#{version}."}
      {:error, reason} -> {:error, reason}
      _ -> {:error, "Hex archive does not identify #{name}@#{version}."}
    end
  end

  # Read only a single target from the *in-memory* tarball. Source files,
  # build steps and unrelated platform variants never reach the code path.
  defp bundle(contents) do
    prefix = "lmx/otp-#{System.otp_release()}/"

    files =
      for {path, bytes} <- contents,
          name = List.to_string(path),
          String.starts_with?(name, prefix),
          do: {String.replace_prefix(name, prefix, ""), bytes}

    with {"extension.json", bytes} <- List.keyfind(files, "extension.json", 0),
         {:ok, manifest} when is_map(manifest) <- JSON.decode(bytes) do
      {:ok, files, manifest}
    else
      _ ->
        {:error,
         "No valid #{prefix}extension.json. Ask the publisher for an lmx build for this OTP version."}
    end
  end

  defp files_match(files, %{"ebin" => paths, "package" => package}) do
    apps = Enum.map(paths, &Enum.at(String.split(&1, "/"), 1))
    available = MapSet.new(apps ++ Map.keys(Package.inventory()))

    if Enum.all?(files, fn {file, _} -> carried?(String.split(file, "/"), apps) end) do
      check_apps(files, apps, available, package)
    else
      {:error, "The package must contain only declared, portable BEAM apps and their data."}
    end
  end

  defp check_apps(files, apps, available, package) do
    case Enum.find(apps, &(not valid_app?(files, &1, available, package))) do
      nil ->
        :ok

      app ->
        {:error,
         "Invalid #{app}.app identity, version or runtime dependencies. Check lmx extension inventory."}
    end
  end

  # Only after consent and checksum verification. Read a single term as
  # data, without evaluating expressions or loading the application.
  defp valid_app?(files, app, available, package) do
    with {_, data} when byte_size(data) <= 1_048_576 <-
           List.keyfind(files, "lib/#{app}/ebin/#{app}.app", 0),
         {:ok, tokens, _} <- :erl_scan.string(String.to_charlist(data)),
         {:ok, {:application, name, properties}} when is_atom(name) <-
           :erl_parse.parse_term(tokens),
         true <- Atom.to_string(name) == app and Keyword.keyword?(properties),
         true <-
           app != package["name"] or properties[:vsn] == String.to_charlist(package["version"]) do
      available?(properties, available)
    else
      _ -> false
    end
  rescue
    _ in [UnicodeConversionError, ArgumentError] -> false
  end

  defp available?(properties, available) do
    required = Keyword.get(properties, :applications, [])
    included = Keyword.get(properties, :included_applications, [])
    optional = Keyword.get(properties, :optional_applications, [])

    Enum.all?([required, included, optional], &is_list/1) and
      Enum.all?((required ++ included) -- optional, fn dep ->
        is_atom(dep) and Atom.to_string(dep) in available
      end)
  end

  defp carried?(["extension.json"], _), do: true

  defp carried?(["lib", app, "ebin", file], apps),
    do: app in apps and (file == "#{app}.app" or String.ends_with?(file, ".beam"))

  defp carried?(["lib", app, "priv" | [_ | _] = files], apps) do
    app in apps and not String.ends_with?(String.downcase(List.last(files)), [".beam", ".app"])
  end

  defp carried?(_, _), do: false
end
