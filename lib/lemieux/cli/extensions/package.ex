defmodule Lemieux.CLI.Extensions.Package do
  @moduledoc """
  The data shared by the publisher, installer and offline loader.

  The package name is also the OTP app and the personal extension's name.
  This keeps `extension_options` and the installation receipt unambiguous.
  Version ranges belong to the host compatibility declaration. Personal
  config selects one concrete release and its lock identifies the bytes.
  """

  alias Lemieux.Extension

  @reserved ~w(lemieux lmx lemieux_systemone_compaction)
  @type pin :: %{required(String.t()) => String.t()}

  @version_hint "Choose an exact Hex version, for example lemieux_word_count@0.1.0."

  @doc "Checks an exact public Hex package selection without interning input."
  @spec valid?(pin :: term()) :: boolean()
  def valid?(pin), do: is_nil(pin_error(pin))

  # A user who found an included project on GitHub may try its exact
  # version. Tell them why a different version would fail too.
  @doc false
  @spec pin_error(pin :: term()) :: String.t() | nil
  def pin_error(%{"hex" => name, "version" => version} = pin) when map_size(pin) == 2 do
    cond do
      name in @reserved ->
        reserved(name)

      not valid_name?(name) ->
        "Use a lowercase Hex name such as lemieux_greeting."

      not exact?(version) ->
        @version_hint

      true ->
        nil
    end
  end

  def pin_error(_), do: "Use a Hex object with only hex and version, or a local directory name."

  defp reserved(name),
    do:
      "#{name} is reserved. The installed lmx already includes it. See lmx extension catalog or use another Hex name."

  defp valid_name?(name),
    do: is_binary(name) and byte_size(name) <= 100 and Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, name)

  defp exact?(version),
    do:
      is_binary(version) and byte_size(version) <= 100 and
        match?({:ok, %Version{build: nil}}, Version.parse(version))

  @doc false
  @spec parse(argument :: String.t()) :: {:ok, pin()} | {:error, String.t()}
  def parse(argument) do
    with [name, version] <- String.split(argument, "@", parts: 2),
         pin = %{"hex" => name, "version" => version},
         nil <- pin_error(pin) do
      {:ok, pin}
    else
      [name] when name in @reserved -> {:error, reserved(name)}
      [_] -> {:error, @version_hint}
      message -> {:error, message}
    end
  end

  @doc "The applications available in this running host, including its release-only dependencies."
  @spec inventory() :: %{String.t() => String.t()}
  def inventory do
    Map.new(Application.loaded_applications(), fn {app, _, version} ->
      {Atom.to_string(app), to_string(version)}
    end)
  end

  @doc """
  Stable extension facilities provided by this host.

  These describe APIs, never authorization. For example, `knowledge` means
  an extension can use `Lemieux.Extensions.Retrieval`. It says nothing
  about which servers, tools, collections or queries a user permits.
  """
  @spec capabilities() :: [String.t()]
  def capabilities, do: ~w(knowledge mcp model_routes source_memory)

  @doc false
  @spec supports(wanted :: term()) :: :ok | {:error, String.t()}
  def supports(wanted), do: supports(wanted, capabilities())

  defp supports(wanted, available) when is_list(wanted) do
    if Enum.all?(wanted, &capability?/1) and wanted == Enum.uniq(wanted) do
      case wanted -- available do
        [] ->
          :ok

        missing ->
          {:error,
           "This lmx lacks required capabilities (#{Enum.join(missing, ", ")}). Check lmx extension inventory."}
      end
    else
      {:error, "Expected a list of distinct extension capabilities."}
    end
  end

  defp supports(_, _), do: {:error, "Expected extension capabilities as a list."}

  defp capability?(name) when is_binary(name),
    do: Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, name)

  defp capability?(_), do: false

  @doc "Checks the package identity, minimum Lemieux and shared application versions."
  @spec compatible(manifest :: map(), pin :: pin()) :: :ok | {:error, String.t()}
  def compatible(
        %{
          "name" => name,
          "ebin" => paths,
          "extension_api" => api,
          "package" =>
            %{
              "name" => name,
              "version" => version,
              "lemieux" => requirement,
              "requires" => shared
            } = package
        } = manifest,
        %{"hex" => name, "version" => version} = pin
      )
      when is_list(paths) and is_integer(api) and is_binary(requirement) and is_map(shared) do
    with true <- valid?(pin) and not Map.has_key?(manifest, "script"),
         true <- api == Extension.api_version(),
         :ok <- layout(paths, name),
         :ok <- supports(Map.get(package, "capabilities", [])),
         :ok <- matches_lemieux(requirement, Lemieux.version()) do
      shared_versions(shared, inventory())
    else
      false ->
        {:error, "Expected a compiled lmx package for extension API #{Extension.api_version()}."}

      error ->
        error
    end
  end

  def compatible(_, _) do
    {:error, "Expected a compiled lmx package matching the requested Hex name and version."}
  end

  defp layout(["lib/" <> _ | _] = paths, name) do
    if hd(paths) == "lib/#{name}/ebin" and Enum.uniq(paths) == paths and
         Enum.all?(
           paths,
           &(is_binary(&1) and Regex.match?(~r/\Alib\/[a-z][a-z0-9_]*\/ebin\z/, &1))
         ) do
      :ok
    else
      {:error, "Invalid compiled package application directories."}
    end
  end

  defp layout(_, _), do: {:error, "Missing package application directory."}

  defp matches_lemieux(requirement, actual) do
    with {:ok, parsed} <- Version.parse_requirement(requirement),
         true <- Version.match?(actual, parsed) do
      :ok
    else
      _ -> {:error, "Extension requires Lemieux #{requirement}, host has #{actual}."}
    end
  end

  @doc false
  @spec versions?(versions :: term()) :: boolean()
  def versions?(versions) when is_map(versions) do
    Enum.all?(versions, fn {app, vsn} ->
      is_binary(app) and app != "" and is_binary(vsn) and vsn != ""
    end)
  end

  def versions?(_), do: false

  @doc false
  @spec read_target(file :: Path.t() | nil) :: {:ok, map() | nil} | {:error, String.t()}
  def read_target(nil), do: {:ok, nil}

  def read_target(file) do
    with {:ok, contents} <- File.read(file),
         {:ok,
          %{
            "versions" => versions,
            "applications" => apps,
            "extension_api" => api,
            "capabilities" => available
          } = target} <- JSON.decode(contents),
         true <- versions?(apps) and is_list(available) and api == Extension.api_version(),
         :ok <- supports(available, available),
         %{"otp" => otp, "elixir" => elixir, "lemieux" => lemieux} <- versions,
         true <- otp == System.otp_release() and is_binary(lemieux) and is_binary(elixir),
         true <- apps["lemieux"] == lemieux,
         {:ok, _} <- Version.parse(lemieux),
         {:ok, %{major: major}} <- Version.parse(elixir),
         true <-
           major == Version.parse!(System.version()).major and
             Version.compare(elixir, System.version()) != :lt do
      {:ok, target}
    else
      _ ->
        {:error,
         "Expected compatible lmx extension inventory JSON. Check OTP, Elixir and extension API versions."}
    end
  end

  @doc false
  @spec check_target(manifest :: map(), host :: map() | nil) :: :ok | {:error, String.t()}
  def check_target(_, nil), do: :ok

  def check_target(%{"package" => package}, target) do
    with :ok <- distinct_app(package["name"], target["applications"]),
         :ok <- matches_lemieux(package["lemieux"], target["versions"]["lemieux"]),
         :ok <- supports(Map.get(package, "capabilities", []), target["capabilities"]) do
      shared_versions(package["requires"], target["applications"])
    end
  end

  def check_target(_, _), do: {:error, "Use --host together with --package."}

  defp distinct_app(name, apps) do
    if Map.has_key?(apps, name), do: {:error, "The host already includes #{name}."}, else: :ok
  end

  defp shared_versions(required, current) do
    Enum.find_value(required, :ok, fn
      {app, version} when is_binary(app) and is_binary(version) ->
        if current[app] != version,
          do:
            {:error,
             "Extension needs #{app} #{version}, host has #{current[app] || "no such application"}."}

      _ ->
        {:error, "Invalid shared application requirement."}
    end)
  end
end
