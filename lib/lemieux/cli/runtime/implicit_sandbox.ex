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
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Extensions.Permissions

  @spec activation(handle :: Permissions.Handle.t() | nil) :: keyword()
  def activation(%Permissions.Handle{} = handle), do: [active: predicate(handle)]
  def activation(nil), do: []

  defp predicate(handle), do: fn -> Permissions.mode(handle) != :full_auto end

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
      {:implicit_sandbox_v1, %{sandbox | active: nil}, Permissions.mode(handle), handle.store,
       Keyword.delete(opts, :handle)}
    else
      _custom -> environment
    end
  end

  defp identity(environment, _permissions), do: environment
end
