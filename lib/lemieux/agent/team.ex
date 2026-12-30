defmodule Lemieux.Agent.Team do
  @moduledoc """
  **Experimental.** Not part of the stable public API.

  A lead session and its retained specialist sessions on one node.

  A lead uses the ordinary tool loop to create and direct its team. A host can
  also call `command/3` with the same string-keyed actions and pass the
  options from `Lemieux.Extensions.Team` when opening the first member.
  The coordinator retains that host policy for this team's lifetime.
  No process is started by adding the extension or inspecting a session.

  A member keeps an independent transcript, provider, inference allowance and
  tool catalog across assignments. Its team tool permits communication and
  claims, never creation of another team. The lead owns the task list, the
  board log and delegated usage receipts. Stopping the lead drains the team.
  Restoring a transcript never restores a process, permission or paid request.

  The human controls below operate on live session handles. Use a member's
  session id from `snapshot/2` when acting on a selection made earlier.
  A human snapshot includes direct messages between members, while the
  model-facing status and inbox respect each member's audience.
  """

  alias Lemieux.Agent.Team.{Journal, Policy, Recovery, Server}
  alias Lemieux.Session
  alias Lemieux.Session.Delegation
  alias Lemieux.Supervisor, as: Sup

  @type response :: {:ok, map()} | {:error, term()}

  @doc """
  Executes a trusted lead action. A launch is asynchronous. Use `wait`
  with `until` set to `idle` or `change` to wait without polling.
  Host callers that grant a local workspace may also start writers by
  supplying `paths`, or integrate reviewed digests.
  """
  @spec command(parent :: pid(), attrs :: map(), opts :: keyword()) :: response()
  def command(parent, attrs, opts \\ []) do
    writer? = Map.has_key?(attrs, "paths") or attrs["action"] == "integrate"
    with {:ok, policy} <- Policy.new(opts), do: lead(parent, attrs, policy, writer?)
  end

  @doc false
  @spec lead(parent :: pid(), attrs :: map(), policy :: map(), writer? :: boolean()) :: response()
  def lead(parent, attrs, policy, writer?) do
    context = Session.delegation_context(parent)

    with :ok <- Delegation.top_level(context),
         {:ok, server} <- coordinator(parent, context, attrs["action"], policy) do
      call(server, {:command, parent, attrs, writer?})
    else
      {:error, :no_team} -> Journal.observe(parent, attrs)
      error -> error
    end
  end

  @doc false
  @spec member(server :: pid(), session :: pid(), attrs :: map()) :: response()
  def member(server, session, attrs), do: call(server, {:command, session, attrs, false})

  @doc "Reads the roster, task graph and a bounded board page. Accepts after, member and topic."
  @spec snapshot(parent :: pid(), filters :: map()) :: response()
  def snapshot(parent, filters \\ %{}) do
    case live(parent, {:snapshot, filters}) do
      {:error, :no_team} -> Journal.history(parent, filters)
      result -> result
    end
  end

  @doc "Reads the roster and tasks without copying board history or session entries."
  @spec roster(parent :: pid()) :: response()
  def roster(parent) do
    case live(parent, :roster) do
      {:error, :no_team} -> Journal.roster(parent)
      result -> result
    end
  end

  @doc "Opens a live transcript snapshot for inspection without taking ownership of it."
  @spec inspect_member(parent :: pid(), name :: String.t(), session_id :: String.t()) ::
          {:ok, Session.snapshot()} | {:error, term()}
  def inspect_member(parent, name, session_id) do
    with {:ok, view} <- member_view(parent, name, session_id), do: {:ok, view.session}
  end

  @doc "Returns a live session snapshot and the unabridged assignment for the selected member."
  @spec member_view(parent :: pid(), name :: String.t(), session_id :: String.t()) ::
          {:ok, %{session: Session.snapshot(), member: map()}} | {:error, term()}
  def member_view(parent, name, session_id),
    do: live(parent, {:inspect, name, session_id})

  @doc "Sends guidance from the lead. An idle teammate can answer within its remaining allowance."
  @spec message(
          parent :: pid(),
          name :: String.t(),
          text :: String.t(),
          expected :: String.t() | nil
        ) ::
          :ok | {:error, term()}
  def message(parent, name, text, expected \\ nil),
    do: live(parent, {:message, name, text, expected})

  @doc "Cancels the selected session and its outstanding assignments."
  @spec cancel_member(parent :: pid(), name :: String.t(), session_id :: String.t()) ::
          :ok | {:error, term()}
  def cancel_member(parent, name, session_id), do: live(parent, {:cancel, name, session_id})

  @doc "Holds new dispatches. Running turns can finish."
  @spec pause(parent :: pid()) :: :ok | {:error, term()}
  def pause(parent), do: live(parent, :pause)

  @doc "Releases a dispatch hold."
  @spec resume(parent :: pid()) :: :ok | {:error, term()}
  def resume(parent), do: live(parent, :resume)

  @doc "Switches who can claim open tasks. Existing assignments keep their owner."
  @spec mode(parent :: pid(), mode :: String.t()) :: :ok | {:error, term()}
  def mode(parent, mode), do: live(parent, {:mode, mode})

  @doc "Closes the team, cancelling outstanding work and retaining its history."
  @spec stop(parent :: pid()) :: :ok | {:error, term()}
  def stop(parent), do: live(parent, :stop)

  @doc """
  Drains a team before its host closes the lead session.

  Leaves a final checkpoint, including any preserved writer artifacts.
  A settled reader can be reopened with fresh authorization after resume.
  Use `stop/1` when the operator wants to retire the team permanently.
  """
  @spec detach(parent :: pid()) :: :ok | {:error, term()}
  def detach(parent), do: live(parent, :detach)

  @doc false
  @spec lookup(supervisor :: atom(), id :: String.t()) :: {:ok, pid()} | {:error, :no_team}
  def lookup(supervisor, id) do
    case Registry.lookup(Sup.background_registry(supervisor), {:team, id}) do
      [{pid, _}] -> if Process.alive?(pid), do: {:ok, pid}, else: {:error, :no_team}
      [] -> {:error, :no_team}
    end
  end

  defp coordinator(parent, ctx, action, policy) do
    case lookup(ctx.supervisor, ctx.id) do
      {:error, :no_team} when action in ~w(spawn offer reopen mode) ->
        start(parent, ctx, policy, action)

      other ->
        other
    end
  end

  defp start(parent, ctx, policy, action) do
    with :ok <- Policy.authorize(policy, :start, %{parent: parent}),
         {:ok, source} <- Recovery.source(parent, action, policy) do
      budget = Session.share_job_budget(parent)
      opts = {parent, %{ctx | job_budget: budget}, policy, source}

      case DynamicSupervisor.start_child(
             Sup.background_supervisor(ctx.supervisor),
             {Server, opts}
           ) do
        {:error, {:already_started, pid}} -> {:ok, pid}
        result -> result
      end
    end
  end

  defp live(parent, op) do
    ctx = Session.delegation_context(parent)
    with {:ok, pid} <- lookup(ctx.supervisor, ctx.id), do: call(pid, {:host, parent, op})
  catch
    :exit, _ -> {:error, :session_unavailable}
  end

  defp call(server, op) do
    GenServer.call(server, op, :infinity)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal] -> {:error, :no_team}
    :exit, _ -> {:error, :team_unavailable}
  end
end
