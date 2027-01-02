defmodule Lemieux.Session.Contributions do
  @moduledoc false
  alias Lemieux.Contribution.Runtime

  @spec status(session :: GenServer.server()) :: [map()]
  def status(session) do
    {runtime, context} = GenServer.call(session, :contribution_context)
    Runtime.status(runtime, context)
  end

  # Fetch the runtime once. A panel must not combine one runtime's status
  # with another runtime's actions after a session change. Collect status
  # outside the session so a slow callback cannot block its mailbox.
  @spec overview(session :: GenServer.server()) :: Lemieux.Contribution.overview()
  def overview(session) do
    {runtime, context} = GenServer.call(session, :contribution_context)
    statuses = Runtime.status(runtime, context)
    %{statuses: statuses, commands: Runtime.commands(runtime)}
  end

  @spec command(
          session :: GenServer.server(),
          namespace :: String.t(),
          name :: String.t(),
          args :: String.t()
        ) :: {:ok, map()} | {:error, atom()}
  def command(session, namespace, name, args) do
    {runtime, context} = GenServer.call(session, :contribution_context)
    Runtime.command(runtime, namespace, name, args, context)
  end
end
