defmodule Lemieux.Eval do
  @moduledoc """
  Where a session's `elixir` tool evaluates, for a host holding the session.

  `Lemieux.Eval.Sandbox` is the node itself, addressed the way a tool
  addresses it: by the runtime it is mounted in and the session id. A front
  end offering `/attach` has neither — it has a pid — so these three
  functions ask the session for its runtime and go on from there.

  Keeping these functions here lets the core loop run without depending on
  this optional tool. Lookup and detach use `Lemieux.Session.info/1`, while
  attach also needs the session's environment to start a sandbox. All three
  avoid copying the transcript.

  Attaching remains a person's decision, and remains dangerous:
  `Lemieux.Eval.Attach` says why.
  """

  alias Lemieux.Eval.Sandbox
  alias Lemieux.Session

  @doc """
  Points the session's `elixir` tool at a node somebody else is running.

  Synchronous, and blocking: connecting and injecting take a moment, and it is
  a person's command either way, so there is somebody waiting for the answer.
  """
  @spec attach(session :: GenServer.server(), target :: String.t()) ::
          {:ok, node()} | {:error, String.t()}
  def attach(session, target), do: Sandbox.attach(attach_context(session), target)

  @doc "Goes back to evaluating on the node lemieux started for this session."
  @spec detach(session :: GenServer.server()) :: :ok | {:error, String.t()}
  def detach(session), do: Sandbox.detach(context(session))

  @doc "The node the session's `elixir` tool is evaluating on, or `nil` for its own."
  @spec attached(session :: GenServer.server()) :: node() | nil
  def attached(session), do: Sandbox.target(context(session))

  defp context(session) do
    %{id: id, supervisor: supervisor} = Session.info(session)
    %{session_id: id, supervisor: supervisor}
  end

  # Attaching may start the session's sandbox GenServer before its first `eval`
  # call, so it also carries the session's `:environment` without copying the
  # transcript, preserving its credential scrubbing policy.
  defp attach_context(session) do
    %{id: id, supervisor: supervisor, environment: environment} =
      Session.delegation_context(session)

    %{session_id: id, supervisor: supervisor, environment: environment}
  end
end
