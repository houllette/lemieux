defmodule Lemieux.CLI.Extensions.Manager do
  @moduledoc false

  alias Lemieux.CLI.{Config, Extensions, Sanitize}
  alias Lemieux.CLI.Extensions.{Installer, Package, Registry}

  @type result :: :ok | {:error, String.t()}

  @doc "Dispatches a command that manages installed extensions."
  @spec run(args :: [String.t()], flags :: keyword(), opts :: keyword()) :: result()
  def run(args, flags, opts) do
    root = Keyword.get_lazy(opts, :extensions_dir, &Extensions.default_root/0)

    with {:ok, config} <- Config.from_cli(flags, ""),
         path when is_binary(path) <- Config.path(config) do
      selections = Config.get(config, "extensions", [])
      manage(args, %{path: path, selections: selections, root: root, opts: flags ++ opts})
    else
      nil ->
        {:error, "Choose a personal config for extension installation, or pass --config PATH."}

      error ->
        error
    end
  end

  # Before the terminal takes over, only prompt for a missing installation.
  # Verification errors must remain visible. They cannot authorize a repair.
  @doc "Checks the configured package pins during CLI startup."
  @spec startup(options :: Lemieux.CLI.Options.t(), opts :: keyword()) :: result()
  def startup(options, opts) do
    pins = for {:hex, pin} <- options.extensions, do: pin

    check_startup(pins, options.config, opts)
  end

  defp check_startup([], _, _), do: :ok

  defp check_startup(pins, config, opts) do
    path = Config.path(config)
    root = Keyword.get_lazy(opts, :extensions_dir, &Extensions.default_root/0)

    with {:ok, records} <- Installer.receipts(path) do
      if Installer.pending?(pins, records, root) do
        manage(["sync"], %{
          path: path,
          selections: Config.get(config, "extensions", []),
          root: root,
          opts: Keyword.delete(opts, :yes)
        })
      else
        :ok
      end
    end
  end

  defp manage(["sync"], ctx), do: install(ctx, ctx.selections, nil)

  defp manage(["add", value], ctx) do
    with {:ok, pin} <- Package.parse(value),
         :ok <- unused(ctx.selections, pin["hex"]) do
      install(ctx, ctx.selections ++ [pin], pin["hex"])
    end
  end

  defp manage(["update", value], ctx) do
    name = value |> String.split("@", parts: 2) |> hd()

    with {:ok, current} <- selected(ctx.selections, name),
         {:ok, pin} <- update_pin(value, current, ctx) do
      selections =
        Enum.map(ctx.selections, fn
          ^current -> pin
          other -> other
        end)

      install(ctx, selections, name)
    end
  end

  defp manage(["remove", name], ctx) do
    with {:ok, pin} <- selected(ctx.selections, name),
         :ok <-
           Installer.forget(ctx.path, name, fn -> save(ctx, List.delete(ctx.selections, pin)) end) do
      IO.puts("Removed #{name}. Cached builds and personal options are retained.")
    end
  end

  defp manage(_, _), do: {:error, "See lmx help extensions for usage."}

  defp unused(selections, name) do
    if name in selections or Enum.any?(Installer.pins(selections), &(&1["hex"] == name)),
      do: {:error, "#{name} is already selected. Use lmx extension update for a Hex package."},
      else: :ok
  end

  defp selected(selections, name) do
    case Enum.find(Installer.pins(selections), &(&1["hex"] == name)) do
      nil -> {:error, "No such Hex package is selected. Try lmx extension list."}
      pin -> {:ok, pin}
    end
  end

  defp update_pin(value, current, ctx) do
    cond do
      String.contains?(value, "@") ->
        Package.parse(value)

      ctx.opts[:yes] || ctx.opts[:archive] ->
        {:error, "Specify NAME@VERSION to update without reviewing a version."}

      true ->
        latest(current, ctx)
    end
  end

  defp latest(current, ctx) do
    with {:ok, previous} <- Installer.receipts(ctx.path),
         false <-
           Enum.any?(previous, &(&1["hex"] == current["hex"] and &1["source"] == "archive")) do
      latest_hex(current, ctx)
    else
      true ->
        {:error,
         "For a local package, use update NAME@VERSION --archive FILE. Omit --archive to request a different version from Hex."}

      error ->
        error
    end
  end

  defp latest_hex(current, ctx) do
    latest = Keyword.get(ctx.opts, :package_latest, &Registry.latest/2)

    with {:ok, version} <- latest.(current["hex"], ctx.root) do
      if Version.compare(version, current["version"]) == :gt,
        do: Package.parse(current["hex"] <> "@" <> version),
        else: {:error, "No newer stable release. Use NAME@VERSION to choose a different version."}
    end
  end

  defp install(ctx, selections, target) do
    pins = Installer.pins(selections)
    review = fn -> with :ok <- consent(ctx, pins), do: current(ctx) end
    save = if target, do: fn -> save(ctx, selections) end, else: fn -> current(ctx) end
    opts = Keyword.merge(ctx.opts, target: target, review: review, save: save)

    with :ok <- Installer.sync(ctx.path, selections, ctx.root, opts) do
      case pins do
        [] -> IO.puts("No Hex packages selected.")
        _ -> IO.puts("Ready for the next session · #{Enum.map_join(pins, ", ", &label/1)}")
      end
    end
  end

  defp current(ctx) do
    with {:ok, config} <- Config.load(ctx.path) do
      if Config.get(config, "extensions", []) == ctx.selections, do: :ok, else: edited()
    end
  end

  defp edited,
    do: {:error, "Config changed during installation. Retry with the current selections."}

  defp save(ctx, selections) do
    Config.update(ctx.path, fn settings ->
      if Map.get(settings, "extensions", []) == ctx.selections,
        do: Map.put(settings, "extensions", selections),
        else: edited()
    end)
  end

  defp consent(_, []), do: :ok

  defp consent(ctx, pins) do
    cond do
      ctx.opts[:yes] ->
        :ok

      terminal?(ctx.opts) ->
        confirm(ctx, pins)

      true ->
        {:error,
         "Trusted code requires confirmation. Review the pins and repeat this command with --yes. For startup, run lmx extension sync --yes or use --no-user-extensions."}
    end
  end

  defp terminal?(opts) do
    Keyword.get_lazy(opts, :interactive?, fn ->
      io = :io.getopts(:standard_io)
      is_list(io) and io[:stdin] == true and Sanitize.terminal?(:stdio, nil)
    end)
  end

  defp confirm(ctx, pins) do
    origin =
      if ctx.opts[:archive], do: "a local archive without a registry signature", else: "Hex"

    before = ctx.selections |> Installer.pins() |> Enum.map_join(", ", &label/1)
    after_pins = Enum.map_join(pins, ", ", &label/1)
    IO.puts("Current pins · #{if before == "", do: "none", else: before}")
    IO.puts("Requested pins · #{after_pins}")
    IO.puts("Extensions run as trusted code with access to files, credentials and tools.")
    read = Keyword.get(ctx.opts, :read, &IO.gets/1)

    case read.("Install missing packages from #{origin}? [y/N] ") do
      answer when is_binary(answer) ->
        if String.downcase(String.trim(answer)) in ["y", "yes"], do: :ok, else: declined()

      _ ->
        declined()
    end
  end

  defp declined,
    do:
      {:error,
       "Installation cancelled. Use --no-user-extensions to start without these packages."}

  defp label(pin), do: "#{pin["hex"]}@#{pin["version"]}"
end
