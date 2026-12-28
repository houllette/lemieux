defmodule Lemieux.Tools.FileOps do
  @moduledoc """
  Deleting a file through a session's environment.

  Both `apply_patch` and `Lemieux.Checkpoint` need to delete files, for
  example when undoing a turn that created a file in a container.

  An environment that implements the optional
  `c:Lemieux.Environment.delete_file/3` is asked directly (`Lemieux.Environment.Local`
  does), and any other gets `rm -f -- <relative_path>` through its own command
  runner inside `cwd`, after lexical confinement that leaves symlinks
  unresolved on the host and preserves container-relative paths. Deleting with
  `File.rm/1` here instead would work for the local environment and silently
  delete the wrong file, or nothing, everywhere else.
  """

  alias Lemieux.Environment
  alias Lemieux.Tools.Search.Command
  alias Lemieux.Tools.Search.Scope

  @doc "Deletes the file at `path`, relative to `cwd`, through `environment`."
  @spec delete(environment :: Environment.t(), cwd :: Path.t(), path :: String.t()) ::
          :ok | {:error, term()}
  def delete(environment, cwd, path) when is_binary(path) do
    case Environment.delete_file(environment, cwd, path) do
      {:error, :unsupported} ->
        with {:ok, relative} <- confined(environment, cwd, path),
             do: remove(environment, cwd, relative)

      :ok ->
        :ok

      {:error, _reason} = error ->
        error
    end
  end

  # Lexical confinement without resolving the terminal symlink on the host:
  # `rm -f -- <relative>` runs inside the environment's `cwd`, unlinking a
  # symlink itself rather than its target and keeping container paths valid.
  defp confined(environment, cwd, path) do
    mapped = Environment.workspace_path(environment, cwd, path)

    case Path.safe_relative(Scope.relativize(cwd, mapped)) do
      {:ok, relative} when relative in ["", "."] -> {:error, :eisdir}
      {:ok, relative} -> {:ok, relative}
      :error -> {:error, :outside_worktree}
    end
  end

  defp remove(environment, cwd, relative) do
    command = "rm -f -- " <> Command.quote_argument(relative)

    case Command.run(environment, cwd, command, timeout_ms: 10_000) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{status: status, output: output}} -> {:error, {:rm, status, String.trim(output)}}
      {:error, reason} -> {:error, reason}
    end
  end
end
