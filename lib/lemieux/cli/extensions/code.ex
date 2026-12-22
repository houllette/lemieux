defmodule Lemieux.CLI.Extensions.Code do
  @moduledoc false

  # Code ownership is VM-wide. Check every carried module, including modules
  # that have not been loaded yet, before putting any new directory on the
  # path. Checking only the extension's entry module let two otherwise valid
  # bundles silently run whichever dependency happened to load first.
  @doc "Installs extension code from the selected paths and reports the loaded identities."
  @spec install(paths :: [Path.t()], name :: String.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, String.t()}
  def install(paths, name) do
    with {:ok, beams} <- read(paths),
         :ok <- defines(beams, name),
         {:ok, _} <- compatible(beams, %{}) do
      Enum.each(paths, &Code.prepend_path/1)

      case load(beams) do
        :ok ->
          {:ok, Enum.sort(Enum.map(beams, fn {module, _, _, md5} -> {inspect(module), md5} end))}

        {:error, _} = error ->
          error
      end
    end
  end

  # Check the whole ordered set before any path is installed. Two clean
  # bundles can disagree about a private dependency in a previously empty VM.
  @doc "Checks for conflicting code before loading a set of extensions."
  @spec preflight(paths :: [Path.t()], name :: String.t(), seen :: map()) ::
          {:ok, map()} | {:error, String.t()}
  def preflight(paths, name, seen) do
    with {:ok, files, seen} <- application_paths(paths, seen),
         {:ok, beams} <- read_beams(files),
         :ok <- defines(beams, name),
         :ok <- exports_contract(beams, name) do
      compatible(beams, seen)
    end
  end

  defp exports_contract(beams, name) do
    {module, _, bytes, _} = Enum.find(beams, fn {mod, _, _, _} -> inspect(mod) == name end)

    with {:ok, {^module, [exports: exports]}} <- :beam_lib.chunks(bytes, [:exports]),
         true <- {:apply, 2} in exports or {:routes, 1} in exports do
      :ok
    else
      _ -> {:error, "#{name} does not export apply/2 or routes/1."}
    end
  end

  defp read(paths) do
    with {:ok, files, _} <- application_paths(paths, %{}), do: read_beams(files)
  end

  # Two apps can ship disjoint BEAM modules but still redirect priv_dir/1
  # or substitute the .app file. Reserve those names alongside modules.
  # List literal paths since even a home directory can contain [ or *.
  defp application_paths(paths, seen) do
    Enum.reduce_while(paths, {:ok, [], seen}, fn dir, {:ok, files, known} ->
      with {:ok, entries} <- File.ls(dir),
           {:ok, checked} <- reserve_apps(entries, dir, known) do
        {:cont, {:ok, beam_paths(entries, dir) ++ files, checked}}
      else
        {:error, reason} when is_binary(reason) -> {:halt, {:error, reason}}
        _ -> {:halt, {:error, "Cannot read #{dir}."}}
      end
    end)
  end

  defp beam_paths(entries, dir),
    do: for(file <- entries, String.ends_with?(file, ".beam"), do: Path.join(dir, file))

  defp reserve_apps(entries, dir, known) do
    entries
    |> Enum.filter(&String.ends_with?(&1, ".app"))
    |> Enum.reduce_while({:ok, known}, fn file, {:ok, seen} ->
      path = Path.expand(file, dir)
      key = {:app, file}
      existing = Map.get_lazy(seen, key, fn -> app_path(file) end)

      if existing in [nil, path],
        do: {:cont, {:ok, Map.put(seen, key, path)}},
        else: {:halt, {:error, "#{file} conflicts with another application in this host."}}
    end)
  end

  defp app_path(file) do
    case :code.where_is_file(String.to_charlist(file)) do
      :non_existing -> nil
      path -> Path.expand(to_string(path))
    end
  end

  defp read_beams(files) do
    Enum.reduce_while(files, {:ok, []}, fn path, {:ok, beams} ->
      with {:ok, %{type: :regular}} <- File.lstat(path),
           {:ok, bytes} <- File.read(path),
           {:ok, {module, md5}} <- :beam_lib.md5(bytes),
           true <- Path.basename(path) == "#{module}.beam" do
        {:cont, {:ok, [{module, path, bytes, Base.encode16(md5, case: :lower)} | beams]}}
      else
        _ ->
          {:halt, {:error, "#{path} must be a real beam file named for its module (no symlink)"}}
      end
    end)
  end

  defp defines(beams, name) do
    if Enum.any?(beams, fn {module, _, _, _} -> inspect(module) == name end),
      do: :ok,
      else: {:error, "#{name} is not defined by the extension's beams"}
  end

  defp compatible(beams, known) do
    Enum.reduce_while(beams, {:ok, known}, fn {module, path, _bytes, digest}, {:ok, seen} ->
      existing = Map.get_lazy(seen, module, fn -> existing_digest(module) end)

      if existing in [nil, digest] do
        {:cont, {:ok, Map.put(seen, module, digest)}}
      else
        {:halt,
         {:error,
          "#{inspect(module)} in #{path} conflicts with code already available in this VM; restart with compatible extension dependencies"}}
      end
    end)
  end

  defp existing_digest(module) do
    case :code.is_loaded(module) do
      {:file, _} -> module.module_info(:md5) |> Base.encode16(case: :lower)
      false -> path_digest(:code.which(module))
    end
  end

  defp path_digest(:non_existing), do: nil

  defp path_digest(path) when is_list(path) do
    case :beam_lib.md5(path) do
      {:ok, {_, md5}} -> Base.encode16(md5, case: :lower)
      _ -> :unreadable
    end
  end

  defp path_digest(_), do: :reserved

  defp load(beams) do
    Enum.reduce_while(beams, :ok, fn {module, path, bytes, _}, :ok ->
      # Loading from the bytes we verified pins lazy dependencies too. Merely
      # reserving their names would still let a later path change replace them.
      result =
        if :code.is_loaded(module) == false,
          do: :code.load_binary(module, String.to_charlist(path), bytes),
          else: {:module, module}

      case result do
        {:module, ^module} ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, "could not load #{inspect(module)} from #{path}: #{inspect(reason)}"}}
      end
    end)
  end

  @doc "Compiles extension source and checks the resulting module."
  @spec compile(path :: Path.t(), source :: String.t(), module :: module()) ::
          {:ok, map()} | {:error, String.t()}
  def compile(path, source, module) do
    # Scripts are trusted Elixir, not a sandbox. The returned compiler list is
    # the authority for what this file defined; ensure_loaded alone accepted
    # an empty file claiming somebody else's already-loaded extension.
    declarations = source |> Code.string_to_quoted!(file: path) |> declarations(nil)
    conflict = Enum.find([module | declarations], &(:code.which(&1) != :non_existing))

    if conflict do
      {:error, "#{inspect(conflict)} is already available in this VM; restart to load #{path}"}
    else
      compiled = Code.compile_string(source, path)

      if List.keymember?(compiled, module, 0),
        do: {:ok, Map.new(compiled, fn {mod, _beam} -> {mod, mod.module_info(:md5)} end)},
        else: {:error, "#{inspect(module)} is not defined by #{path}"}
    end
  rescue
    error in [CompileError, SyntaxError, TokenMissingError, MismatchedDelimiterError] ->
      {:error, "#{path} did not compile: #{Exception.message(error)}"}
  end

  # Literal module declarations cover ordinary extension scripts, including
  # nested helper modules. This catches accidental collisions before compile
  # can replace code. Trusted Elixir can still invoke the code server itself;
  # this preflight is not a sandbox for hostile programs.
  defp declarations({:defmodule, _, [{:__aliases__, _, parts}, body]}, parent) do
    module =
      case parts do
        [Elixir | rest] -> Module.concat(rest)
        _ -> if parent, do: Module.concat([parent | parts]), else: Module.concat(parts)
      end

    [module | declarations(body, module)]
  end

  defp declarations(tuple, parent) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> declarations(parent)

  defp declarations(list, parent) when is_list(list),
    do: Enum.flat_map(list, &declarations(&1, parent))

  defp declarations(_, _), do: []
end
