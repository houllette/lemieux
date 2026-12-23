defmodule Lemieux.Benchmark.WorkspaceSnapshot do
  @moduledoc false

  @ignored MapSet.new([".git", ".elixir_ls", "_build", "deps"])

  @type t :: %{optional(String.t()) => binary()}

  @type format :: :contents | :file_modes

  @doc "Records a workspace in the requested comparison format."
  @spec capture(root :: Path.t(), format()) :: {:ok, t()} | {:error, term()}
  def capture(root, format \\ :contents) when is_binary(root), do: walk({root, format}, "", %{})

  # A control must only receive the inputs covered by its snapshot. In
  # particular, an unchecked dependency or Git hook must not decide its result.
  @doc "Copies the review fixture into the benchmark workspace."
  @spec copy_review_fixture(source :: Path.t(), destination :: Path.t()) :: :ok | {:error, term()}
  def copy_review_fixture(source, destination) do
    with {:ok, names} <- File.ls(source),
         :ok <- File.mkdir(destination) do
      result =
        names
        |> Enum.reject(&ignored?("", &1))
        |> Enum.reduce_while(:ok, fn name, :ok -> copy_entry(source, destination, name) end)

      if result != :ok, do: File.rm_rf!(destination)
      result
    end
  end

  defp copy_entry(source, destination, name) do
    case File.cp_r(Path.join(source, name), Path.join(destination, name)) do
      {:ok, _paths} -> {:cont, :ok}
      {:error, reason, path} -> {:halt, {:error, {:copy_fixture, path, reason}}}
    end
  end

  @doc "Computes a deterministic fingerprint of a workspace snapshot."
  @spec digest(snapshot :: t()) :: String.t()
  def digest(snapshot) when is_map(snapshot) do
    snapshot
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {path, digest} -> [path, 0, digest] end)
    |> Lemieux.Contract.sha256()
  end

  @doc "Lists paths whose recorded state differs between the two snapshots."
  @spec changed(before :: t(), after_snapshot :: t()) :: [String.t()]
  def changed(before, after_snapshot) when is_map(before) and is_map(after_snapshot) do
    before
    |> Map.keys()
    |> Kernel.++(Map.keys(after_snapshot))
    |> Enum.uniq()
    |> Enum.filter(&(Map.get(before, &1) != Map.get(after_snapshot, &1)))
    |> Enum.sort()
  end

  defp walk({root, _format} = context, relative, snapshot) do
    directory = if relative == "", do: root, else: Path.join(root, relative)

    case File.ls(directory) do
      {:ok, names} -> walk_names(names, context, relative, snapshot)
      {:error, reason} -> {:error, {:snapshot_list, relative, reason}}
    end
  end

  defp walk_names(names, context, relative, snapshot) do
    names
    |> Enum.sort()
    |> Enum.reject(&ignored?(relative, &1))
    |> Enum.reduce_while({:ok, snapshot}, fn name, {:ok, snapshot} ->
      path = if relative == "", do: name, else: Path.join(relative, name)
      step(visit(context, path, snapshot))
    end)
  end

  defp visit({root, _format} = context, path, snapshot) do
    full = Path.join(root, path)

    case File.lstat(full) do
      {:ok, stat} -> visit_type(stat, context, path, full, snapshot)
      {:error, reason} -> {:error, {:snapshot_stat, path, reason}}
    end
  end

  defp visit_type(%{type: :directory}, context, path, _full, snapshot),
    do: walk(context, path, snapshot)

  defp visit_type(%{type: :regular, mode: mode}, {_root, format}, path, full, snapshot) do
    case File.read(full) do
      {:ok, contents} -> {:ok, Map.put(snapshot, path, file_digest(contents, mode, format))}
      {:error, reason} -> {:error, {:snapshot_read, path, reason}}
    end
  end

  defp visit_type(%{type: :symlink}, _context, path, full, snapshot) do
    case File.read_link(full) do
      {:ok, target} -> {:ok, Map.put(snapshot, path, digest("link", target))}
      {:error, reason} -> {:error, {:snapshot_link, path, reason}}
    end
  end

  defp visit_type(%{type: type}, _context, path, _full, snapshot),
    do: {:ok, Map.put(snapshot, path, digest("other", inspect(type)))}

  defp step({:ok, snapshot}), do: {:cont, {:ok, snapshot}}
  defp step({:error, reason}), do: {:halt, {:error, reason}}

  defp ignored?("", name), do: MapSet.member?(@ignored, name)
  defp ignored?(_relative, _name), do: false

  defp file_digest(contents, _mode, :contents), do: digest("file", contents)

  defp file_digest(contents, mode, :file_modes),
    do: digest("file-with-mode", [<<Bitwise.band(mode, 0o7777)::16>>, contents])

  defp digest(type, contents),
    do: :crypto.hash(:sha256, [type, 0, contents])
end
