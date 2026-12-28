defmodule Lemieux.CLI.Extensions.Catalog do
  @moduledoc false

  alias Lemieux.CLI.{Config, Extensions, Options, Sanitize}
  alias Lemieux.CLI.Extensions.{Cache, Installer, Package}

  @doc false
  @spec show() :: :ok
  def show do
    IO.puts("""
    Included with lmx · works without an extension install
      Coding tools, planning, verification, checkpoints and local agent memory
      Browser verification · lmx browser status · lmx browser install blood
      System One Compaction · runs when a provider is configured
      https://hex.pm/packages/lemieux_systemone_compaction

    Optional Hex packages · review the code before installing
      Word Count · count words locally
      lmx extension add lemieux_word_count@0.1.0

      Arcana Client · configure a personal MCP server and grant lookup first
      https://github.com/houllette/lemieux_arcana/tree/main/client
      lmx extension add lemieux_arcana_client@0.1.0

    Build your own
      lmx extension new audit                       Local script
      lmx extension new lemieux_audit --project     Mix project with tests and CI
      https://github.com/houllette/lemieux_word_count · example tool

    External storage · configure access in the host
      https://github.com/houllette/lemieux_arcana · Arcana over MCP or in Elixir
      https://github.com/houllette/lemieux_relations_memory · Relations storage and graph lookup

    See lmx help extensions for package installation.
    """)
  end

  @doc "Prints the selection and metadata for the requested extensions."
  @spec inspect_set(args :: [String.t()], flags :: keyword(), root :: Path.t()) ::
          :ok | {:error, String.t()}
  def inspect_set(args, flags, root) do
    with {:ok, config} <- read_config(flags),
         path = Config.path(config),
         {:ok, records} <- Installer.receipts(path) do
      selections = Config.get(config, "extensions", [])
      pins = Installer.pins(selections)

      display(args, %{
        pins: pins,
        records: records,
        selections: selections,
        path: path,
        root: root
      })
    end
  end

  # Listing an empty home should not create a personal config.
  defp read_config(flags) do
    case flags[:config] || Options.env("LMX_CONFIG") do
      "none" ->
        {:ok, nil}

      nil ->
        if File.exists?(Config.default_path()),
          do: Config.load(Config.default_path()),
          else: {:ok, nil}

      path ->
        Config.load(Path.expand(path))
    end
  end

  defp display(["list"], ctx) do
    local = Extensions.list(root: ctx.root)

    Enum.each(local, fn ext ->
      IO.puts(Sanitize.visible("#{ext.name} · #{ext.kind} · #{status(ext.status)}"))
    end)

    Enum.each(ctx.pins, fn pin ->
      IO.puts("#{label(pin)} · #{package_status(ctx, pin)}")
    end)

    if local == [] and ctx.pins == [] do
      IO.puts(
        "No personal extensions. Run lmx extension catalog for included features and examples."
      )
    end

    :ok
  end

  defp display(["info", name], ctx) do
    case Enum.find(ctx.pins, &(&1["hex"] == name)) do
      nil ->
        local_info(ctx.root, name)

      pin ->
        IO.puts("#{label(pin)} · #{package_status(ctx, pin)}")

        if receipt = record(ctx, pin) do
          IO.puts(
            "SHA-256 #{receipt["sha256"]}\nOTP #{receipt["otp"]}\nLock #{Sanitize.visible(Installer.lock_path(ctx.path))}"
          )
        end

        :ok
    end
  end

  defp display(["doctor"], ctx) do
    selections = Enum.map(ctx.selections, &Extensions.selection/1)

    with {:ok, installed} <- Installer.resolve(ctx.path, ctx.pins, ctx.root),
         :ok <- Extensions.check_set(selections, ctx.root, installed) do
      display(["list"], ctx)
      IO.puts("Extension checks passed. No extension code ran.")
    end
  end

  defp local_info(root, name) do
    case Enum.find(Extensions.list(root: root), &(&1.name == name)) do
      nil ->
        {:error, "No such extension. Run lmx extension list."}

      ext ->
        IO.puts(
          Sanitize.visible("#{ext.name} · #{ext.kind} · #{status(ext.status)}") <>
            "\n" <> Sanitize.visible(ext.directory)
        )
    end
  end

  defp record(ctx, pin), do: Enum.find(ctx.records, &(Map.take(&1, ["hex", "version"]) == pin))

  defp package_status(ctx, pin) do
    case record(ctx, pin) do
      nil ->
        "run lmx extension sync"

      receipt ->
        dir = Cache.directory(ctx.root, receipt["sha256"])

        with :ok <- Cache.verify(ctx.root, receipt["sha256"], receipt["bundle"]),
             {:ok, manifest} <- Extensions.inspect_manifest(dir),
             :ok <- Package.compatible(manifest, pin) do
          "#{receipt["source"]} · installed"
        else
          {:error, reason} -> "unavailable · #{Sanitize.visible(reason)}"
        end
    end
  end

  defp label(pin), do: "#{pin["hex"]}@#{pin["version"]}"
  defp status(:ok), do: "loads"
  defp status({:error, reason}), do: "will not load: #{reason}"

  @doc "Prints the inventory of extensions shipped with the CLI."
  @spec inventory() :: :ok
  def inventory do
    IO.puts(
      JSON.encode!(%{
        "versions" => Extensions.versions(),
        "extension_api" => Lemieux.Extension.api_version(),
        "capabilities" => Package.capabilities(),
        "applications" => Package.inventory()
      })
    )
  end
end
