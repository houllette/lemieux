defmodule Lemieux.Feedback.SourceSelection do
  @moduledoc """
  **Experimental.** Not part of the stable public API.

  A curator's exact inputs for a public verifier in a larger repository.

  Read only the named files in a trusted pre-change checkout. Unlike an
  automatic capture this makes no claim about the rest of the tree. Bind
  the file list and the host's immutable runtime argument to the draft.
  A successful review still requires an unchanged check on both controls.
  """
  alias Lemieux.Benchmark.SecretFiles
  alias Lemieux.Contract
  import Bitwise

  @excluded ~w(.git .lmx .elixir_ls _build deps node_modules .venv venv __pycache__ target)
  @max_file 65_536
  @max_total 262_144

  @doc "Copies the selected source files for the feedback command."
  @spec copy(source :: Path.t(), target :: Path.t(), selection :: map(), command :: [String.t()]) ::
          {:ok, map()} | {:error, term()}
  def copy(source, target, %{paths: paths, image: image}, command)
      when is_list(paths) and length(paths) in 1..128 and is_binary(image) do
    with true <- Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, image) and image in command,
         true <- Enum.all?(paths, &valid?/1) and length(Enum.uniq(paths)) == length(paths),
         {:ok, %{type: :directory}} <- File.lstat(source),
         {:ok, files} <- read(source, paths),
         :ok <- File.mkdir_p(Path.dirname(target)),
         :ok <- File.mkdir(target),
         :ok <- File.chmod(target, 0o700),
         :ok <- write(target, files) do
      {:ok, manifest(paths, image, command)}
    else
      false -> {:error, :invalid_source_selection}
      {:error, _} = error -> error
      _unavailable -> {:error, :unavailable_source_selection}
    end
  end

  def copy(_, _, _, _), do: {:error, :invalid_source_selection}

  defp manifest(paths, image, command) do
    %{
      "scope" => "only_listed_files",
      "paths" => Enum.sort(paths),
      "image" => image,
      "verifier_sha256" => Contract.digest(%{"command" => command})
    }
  end

  @doc "Checks the source selection against the snapshot and command."
  @spec verify(selection :: map(), snapshot :: map(), command :: [String.t()]) ::
          :ok | {:error, :selection_changed}
  def verify(%{"image" => image} = selection, snapshot, command) do
    paths = Map.keys(snapshot)

    if is_binary(image) and Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, image) and
         image in command and selection == manifest(paths, image, command),
       do: :ok,
       else: {:error, :selection_changed}
  end

  def verify(_, _, _), do: {:error, :selection_changed}

  defp valid?(path) when is_binary(path) and byte_size(path) in 1..512 do
    String.valid?(path) and Path.type(path) == :relative and
      not String.contains?(path, ["\\", "*", "?", <<0>>]) and
      Enum.all?(String.split(path, "/"), fn part ->
        part not in ["", ".", ".."] and String.downcase(part) not in @excluded and
          not SecretFiles.secret?(part)
      end)
  end

  defp valid?(_), do: false

  defp read(source, paths) do
    Enum.reduce_while(paths, {:ok, {[], @max_total}}, fn path, {:ok, {files, left}} ->
      case read_file(source, path, left) do
        {:ok, file, size} -> {:cont, {:ok, {[file | files], left - size}}}
        _unavailable -> {:halt, {:error, {:unavailable_selected_file, path}}}
      end
    end)
  end

  defp read_file(source, path, left) do
    with {:ok, %{type: :regular, mode: mode, size: size} = before} <-
           stat(source, Path.split(path)),
         true <- size <= min(left, @max_file) and band(mode, 0o7000) == 0,
         full = Path.join(source, path),
         {:ok, bytes} <- File.open(full, [:read, :binary], &IO.binread(&1, size + 1)),
         bytes = if(bytes == :eof, do: "", else: bytes),
         true <- is_binary(bytes) and byte_size(bytes) == size,
         {:ok, after_read} <- stat(source, Path.split(path)),
         true <- Map.delete(before, :atime) == Map.delete(after_read, :atime) do
      {:ok, {path, bytes, band(mode, 0o777)}, size}
    end
  end

  defp stat(root, [name]), do: File.lstat(Path.join(root, name))

  defp stat(root, [name | rest]) do
    directory = Path.join(root, name)
    with {:ok, %{type: :directory}} <- File.lstat(directory), do: stat(directory, rest)
  end

  defp write(root, {files, _remaining}) do
    Enum.reduce_while(files, :ok, fn {name, bytes, mode}, :ok ->
      target = Path.join(root, name)

      with :ok <- File.mkdir_p(Path.dirname(target)),
           :ok <- File.write(target, bytes, [:exclusive]),
           :ok <- File.chmod(target, mode) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end
end
