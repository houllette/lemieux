defmodule Lemieux.CLI.Runtime.ImplicitSandbox do
  @moduledoc """
  Relates the stock sandbox's live permission switch to a recall scope.

  The default sandbox must follow changes to the session's permission
  handle. The handle owns a fresh atomics reference on every launch. Hashing
  its callback verbatim prevented a second ordinary lmx process from ever
  matching the first one's experience, even in the same directory.

  Recognize only our own callback over the exact handle in the active
  permission specification. Compare its current mode, store, configured
  rules and the rest of the sandbox. Other callbacks and environments keep
  their full identity. This digest is only a retrieval key. Execution always
  uses the original environment and checks live authority.
  """

  alias Lemieux.Contract
  alias Lemieux.Environment
  alias Lemieux.Environment.Local
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Extensions.Permissions

  @doc "Derives the sandbox activation predicate from the current permission handle."
  @spec activation(handle :: Permissions.Handle.t() | nil) :: keyword()
  def activation(%Permissions.Handle{} = handle), do: [active: predicate(handle)]
  def activation(nil), do: []

  defp predicate(handle), do: fn -> Permissions.mode(handle) != :full_auto end

  @doc false
  @spec parent_access(handle :: Permissions.Handle.t() | nil, cwd :: Path.t()) ::
          nil | {Path.t(), (-> boolean())}
  def parent_access(nil, _cwd), do: nil

  def parent_access(handle, cwd) do
    cwd = Path.expand(cwd)
    actual = Sandbox.real(cwd)
    parent = Path.dirname(actual)
    home = Sandbox.real(System.user_home!())
    shallow? = length(Path.split(parent)) <= 2 or length(Path.split(cwd)) <= 3

    # Never widen into a home directory, filesystem root or a shared
    # top-level directory. A symlink to a different tree has no unambiguous
    # parent, so leave that session confined to its starting directory too.
    if not shallow? and home not in [actual, parent] and
         parent == Sandbox.real(Path.dirname(cwd)) and Path.basename(actual) == Path.basename(cwd) do
      {cwd, full_auto(handle)}
    end
  end

  defp full_auto(handle), do: fn -> Permissions.mode(handle) == :full_auto end

  @doc "Identifies the environment and permissions used by the implicit sandbox."
  @spec digest(environment :: Environment.t(), permissions :: {module(), keyword()} | nil) ::
          String.t()
  def digest(environment, permissions) do
    # Plain external term encoding can depend on the order in which atoms
    # were loaded. Two fresh VMs must agree on the same sandbox struct.
    environment
    |> identity(permissions)
    |> :erlang.term_to_binary([:deterministic])
    |> Contract.sha256()
  end

  defp identity({Sandbox, %Sandbox{active: active} = sandbox} = environment, {Permissions, opts})
       when is_function(active, 0) do
    with %Permissions.Handle{} = handle <- opts[:handle],
         ^active <- predicate(handle) do
      inner = local_identity(sandbox.inner, handle)

      {:implicit_sandbox_v1, %{sandbox | active: nil, inner: inner}, Permissions.mode(handle),
       handle.store, Keyword.delete(opts, :handle)}
    else
      _custom -> environment
    end
  end

  defp identity({Local, %Local{parent_access: {_, _}}} = env, {Permissions, opts}) do
    case opts[:handle] do
      %Permissions.Handle{} = handle ->
        {local_identity(env, handle), Permissions.mode(handle), handle.store,
         Keyword.delete(opts, :handle)}

      _ ->
        env
    end
  end

  defp identity(environment, _permissions), do: environment

  defp local_identity({Local, %Local{parent_access: {cwd, allowed?}} = state} = env, handle) do
    if allowed? == full_auto(handle),
      do: {:local_siblings_v1, cwd, %{state | parent_access: nil}},
      else: env
  end

  defp local_identity(env, _handle), do: env
end
