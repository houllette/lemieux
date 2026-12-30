defmodule Lemieux.Writers.Scoped do
  @moduledoc false
  @behaviour Lemieux.Environment
  alias Lemieux.Checkpoint.Git
  alias Lemieux.Environment
  alias Lemieux.Environment.Local
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Tools.ReadOnlyBash
  alias Lemieux.Writers.Plan

  @impl true
  def read_file(state, cwd, path) do
    with :ok <- access(state, cwd, path, :read),
         do: Environment.read_file(state.environment, cwd, path)
  end

  @impl true
  def list_dir(state, cwd, path) do
    with :ok <- access(state, cwd, path, :read),
         do: Environment.list_dir(state.environment, cwd, path)
  end

  @impl true
  def stream_file(state, cwd, path) do
    with :ok <- access(state, cwd, path, :read),
         do: Environment.stream_file(state.environment, cwd, path)
  end

  @impl true
  def credentials(state), do: Environment.credentials(state.environment)

  @doc "Read-only scripts stay confined when arbitrary commands are not granted."
  @spec read_only_commands(state :: map()) :: {:ok, Environment.t()} | {:error, String.t()}
  @impl true
  def read_only_commands(%{source: _}), do: {:error, "Team writers have no command access."}
  def read_only_commands(state), do: ReadOnlyBash.environment(state.environment)

  @impl true
  def write_file(state, cwd, path, content) do
    with :ok <- permitted(state, cwd, path),
         do: Environment.write_file(state.environment, cwd, path, content)
  end

  @impl true
  def delete_file(state, cwd, path) do
    with :ok <- permitted(state, cwd, path),
         do: Environment.delete_file(state.environment, cwd, path)
  end

  @impl true
  def run(%{commands?: true} = state, command, opts),
    do: Environment.run(state.environment, command, opts)

  def run(state, _command, _opts), do: violation(state, :commands_not_granted)

  defp permitted(state, cwd, path) do
    relative = Path.relative_to(Path.expand(path, cwd), state.cwd)

    cond do
      state[:frozen] != nil and :atomics.get(state.frozen, 1) == 1 ->
        {:error, :sealed_workspace}

      cwd != state.cwd or not Plan.owns?(state.plan, relative) ->
        violation(state, {:outside_writer_scope, path})

      symbolic_local_path?(state, relative) ->
        violation(state, :symbolic_writer_path)

      true ->
        access(state, cwd, path, :write)
    end
  end

  # The lease may live under the host's hidden state directory. Apply its
  # policy to the corresponding source path, including the snapshot's own
  # symlink resolution if the lead has since changed a link.
  defp access(%{source: source, cwd: cwd} = state, cwd, path, operation) do
    with {:ok, full} <- Local.confined(cwd, path),
         :ok <- visible(source, [Local.relative_inside(path, cwd), Path.relative_to(full, cwd)]) do
      if operation == :write and full != Path.expand(path, cwd),
        do: violation(state, :symbolic_writer_path),
        else: :ok
    end
  end

  defp access(%{source: _}, _cwd, _path, _operation), do: {:error, :outside_worktree}
  defp access(_state, _cwd, _path, _operation), do: :ok

  @doc false
  @spec visible(source :: map(), paths :: [Path.t()]) :: :ok | {:error, :eacces}
  def visible(source, paths) do
    if Enum.any?(paths, &protected?(source.environment, source.cwd, &1)),
      do: {:error, :eacces},
      else: :ok
  end

  defp protected?({Sandbox, %{inner: inner, hidden: hidden}} = env, cwd, path) do
    # Compare the physical snapshot path as well as the live source. A new
    # link at a formerly hidden directory can now point to a public location.
    target = Path.join(cwd, path)

    Sandbox.protected?(env, cwd, path) or
      (Enum.any?(hidden, &Sandbox.within?(target, &1)) and Sandbox.sandboxed?(env)) or
      protected?(inner, cwd, path)
  end

  defp protected?(_env, _cwd, _path), do: false

  defp symbolic_local_path?(%{environment: {Environment.Local, _}} = state, relative),
    do: symbolic_path?(state.cwd, relative)

  defp symbolic_local_path?(%{environment: Environment.Local} = state, relative),
    do: symbolic_path?(state.cwd, relative)

  defp symbolic_local_path?(_state, _relative), do: false

  defp symbolic_path?(cwd, relative) do
    Git.beyond_link?(cwd, relative) or
      match?({:ok, %{type: :symlink}}, File.lstat(Path.join(cwd, relative)))
  end

  defp violation(state, reason) do
    send(state.coordinator, {:writer_violation, state.plan.id, reason})
    {:error, reason}
  end
end
