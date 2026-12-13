# mix run --no-start scripts/extension_boundaries.exs
# Count *callers*, not calls. A recipe can pass a module as a value without
# importing any of its functions. Read docs/extension-boundaries.md as well.
defmodule ExtensionBoundaries do
  @moduledoc false

  @spec report() :: :ok
  def report do
    directory = Mix.Project.compile_path()

    modules =
      for file <- File.ls!(directory), String.ends_with?(file, ".beam") do
        directory |> Path.join(file) |> read()
      end

    extensions =
      modules
      |> Enum.filter(& &1.extension?)
      |> Enum.reject(&is_nil(&1.family))
      |> Enum.sort_by(& &1.name)

    IO.puts("#{length(extensions)} shipped extensions")
    IO.puts("Extension\tModules\tOutside callers\tImports from other extension families")

    Enum.each(extensions, fn %{name: name, family: family} ->
      {own, outside} = Enum.split_with(modules, &(&1.family == family))
      callers = Enum.count(outside, &(family in &1.uses))

      imports =
        own
        |> Enum.flat_map(& &1.uses)
        |> Enum.uniq()
        |> List.delete(family)
        |> Enum.sort()

      IO.puts(Enum.join([name, length(own), callers, Enum.join(imports, ", ")], "\t"))
    end)
  end

  defp read(file) do
    {:ok, {module, chunks}} = :beam_lib.chunks(String.to_charlist(file), [:attributes, :imports])
    behaviours = Keyword.get_values(chunks[:attributes], :behaviour) |> List.flatten()

    %{
      name: inspect(module),
      family: family(module),
      extension?: Lemieux.Extension in behaviours,
      uses: for({mod, _, _} <- chunks[:imports], family = family(mod), uniq: true, do: family)
    }
  end

  defp family(module) do
    case String.split(Atom.to_string(module), ".") do
      ["Elixir", "Lemieux", "Extensions", name | _] -> name
      _ -> nil
    end
  end
end

ExtensionBoundaries.report()
