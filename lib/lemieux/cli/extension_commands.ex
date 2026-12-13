defmodule Lemieux.CLI.ExtensionCommands do
  @moduledoc """
  Manage trusted extensions. Only explicit install commands contact Hex.
  Inspection reads metadata without running the selected code.
  """

  alias Lemieux.CLI.Extensions
  alias Lemieux.CLI.Extensions.{Catalog, Manager, Project, Scaffold}
  alias Lemieux.CLI.Sanitize

  @flags [
    dir: :string,
    config: :string,
    archive: :string,
    locked: :boolean,
    yes: :boolean,
    project: :boolean
  ]

  @doc "Runs an `extension` subcommand."
  @spec run(argv :: [String.t()], opts :: keyword()) :: :ok | {:error, pos_integer()}
  def run(argv, opts \\ []) do
    with {flags, [cmd | _] = args, []} <- OptionParser.parse(argv, strict: @flags),
         true <- Keyword.keys(flags) -- allowed(cmd) == [],
         :ok <- dispatch(args, flags, opts) do
      :ok
    else
      {:error, message} when is_binary(message) ->
        fail(message)

      _ ->
        fail(
          "usage: lmx extension new NAME | list | catalog | add NAME@VERSION | update NAME | remove NAME | sync | info NAME | doctor | inventory"
        )
    end
  end

  defp allowed("new"), do: [:dir, :project]
  defp allowed("sync"), do: [:config, :locked, :yes, :archive]
  defp allowed(action) when action in ["add", "update"], do: [:config, :yes, :archive]
  defp allowed(action) when action in ["remove", "list", "info", "doctor"], do: [:config]
  defp allowed(_), do: []

  defp dispatch(["catalog"], _, _), do: Catalog.show()
  defp dispatch(["inventory"], _, _), do: Catalog.inventory()

  defp dispatch(["new", name], flags, opts) do
    if flags[:project] do
      directory = flags[:dir] || name

      with :ok <- Project.create(directory, name) do
        IO.puts(
          "Created #{directory}. Run mix deps.get and mix test there. See README.md to try the package."
        )
      end
    else
      new(name, flags[:dir], opts)
    end
  end

  defp dispatch([cmd] = args, flags, opts) when cmd in ["doctor", "list"],
    do: Catalog.inspect_set(args, flags, root(opts))

  defp dispatch(["info", _] = args, flags, opts), do: Catalog.inspect_set(args, flags, root(opts))
  defp dispatch(["sync"] = args, flags, opts), do: Manager.run(args, flags, opts)

  defp dispatch([cmd, _] = args, flags, opts) when cmd in ~w(add update remove),
    do: Manager.run(args, flags, opts)

  defp dispatch(_, _, _), do: {:error, "See lmx help extensions for usage."}

  defp new(name, dir, opts) do
    root = root(opts)
    directory = if dir, do: Path.expand(dir), else: Path.join(root, name)

    case Scaffold.script(directory, name) do
      {:ok, written} ->
        IO.puts("""
        Wrote #{written.script}.
        Load it with lmx --extension #{name}#{if dir, do: " (after moving it under #{root})", else: ""},
        or add "#{name}" to "extensions" in ~/.lmx/config.json.\
        """)

      {:error, message} ->
        {:error, message}
    end
  end

  defp root(opts), do: Keyword.get_lazy(opts, :extensions_dir, &Extensions.default_root/0)

  defp fail(message) do
    IO.puts(:stderr, "lmx: #{Sanitize.visible(message)}")
    {:error, 1}
  end
end
