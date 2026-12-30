defmodule Lemieux.Agent.Team.Integration do
  @moduledoc false

  alias Lemieux.Agent.Team.{Actions, Members, Policy, Scheduler, Wait, Workspace}

  @doc "Run Git and host checks away from the coordinator so cancellation remains responsive."
  @spec start(state :: map(), from :: GenServer.from(), attrs :: map()) :: tuple()
  def start(%{transaction: nil} = state, {caller, _} = from, attrs) do
    with {:ok, accepted} <- parse(attrs["digests"]),
         :ok <- ready(state, accepted) do
      authorize = approval(state.policy, state.parent, accepted, attrs[:path_bytes])

      # A direct request and any later cancel go to the same mailbox in order.
      # A forwarding task could die with the only copy of a successful receipt.
      request = Workspace.request_integration(state.workspace, accepted, authorize)
      tx = %{from: from, request: request, caller: Process.monitor(caller), accepted: accepted}
      {:noreply, Scheduler.commit(%{state | transaction: tx})}
    else
      error -> {:reply, error, state}
    end
  end

  def start(state, _from, _attrs), do: {:reply, {:error, :integrating}, state}

  defp approval(policy, parent, accepted, path_budget) do
    fn paths ->
      grant = %{parent: parent, paths: paths, digests: accepted}
      with :ok <- recordable(paths, path_budget), do: Policy.authorize(policy, :integrate, grant)
    end
  end

  # Direct host commands receive the entire receipt. A model tool must be
  # able to declare its changed files for the lead's verification hook.
  defp recordable(_paths, nil), do: :ok

  defp recordable(paths, limit) do
    if byte_size(JSON.encode!(paths)) <= limit,
      do: :ok,
      else: {:error, :path_receipt_too_large}
  end

  defp parse(digests) when is_list(digests) and length(digests) in 1..8 do
    pairs =
      for %{"name" => name, "digest" => digest} <- digests,
          is_binary(name) and is_binary(digest),
          into: %{},
          do: {name, digest}

    if map_size(pairs) == length(digests), do: {:ok, pairs}, else: {:error, :invalid_digests}
  end

  defp parse(_digests), do: {:error, :invalid_digests}

  defp ready(state, accepted) do
    Enum.reduce_while(accepted, :ok, fn {name, _digest}, _ ->
      case Actions.writer_idle(state, name) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc "Handle only the monitored workspace response. Unrelated messages never settle a writer."
  @spec response(state :: map(), message :: term()) :: tuple()
  def response(%{transaction: tx} = state, message) do
    case :gen_server.check_response(message, tx.request) do
      :no_reply -> {:noreply, state}
      response -> {:noreply, settle(state, response, &Scheduler.commit/1) |> Wait.notify()}
    end
  end

  defp settle(%{transaction: tx} = state, response, commit) do
    Process.demonitor(tx.caller, [:flush])
    state = %{state | transaction: nil}
    result = outcome(response)

    state =
      case result do
        {:ok, receipt} -> seal(state, tx.accepted, receipt)
        {:error, {:integration_unresolved, id, _, _}} -> blocked(state, tx.accepted, id)
        {:error, {:unresolved_integration, id}} -> blocked(state, tx.accepted, id)
        _ -> state
      end

    state = commit.(state)
    GenServer.reply(tx.from, result)
    state
  end

  defp outcome({:reply, result}), do: result
  defp outcome({:error, _}), do: {:error, :workspace_unavailable}

  # The tool may have been cancelled or lost. A blocked rollback must
  # remain discoverable after the lead reads its team status again.
  defp blocked(state, accepted, id) do
    if transaction_id?(id) do
      Enum.reduce(accepted, state, fn {name, _digest}, state ->
        put_in(state.members[name]["recovery_id"], id)
      end)
    else
      state
    end
  end

  @doc "Recognizes only a writer transaction id, never a host's private error details."
  @spec transaction_id?(id :: term()) :: boolean()
  def transaction_id?("transaction-" <> id), do: Lemieux.ID.timestamp(id) != :error
  def transaction_id?(_other), do: false

  defp seal(state, accepted, receipt) do
    Enum.reduce(accepted, state, fn {name, digest}, state ->
      state
      |> update_in([:members, name], &Map.delete(&1, "recovery_id"))
      |> put_in([:members, name, "digest"], digest)
      |> put_in([:members, name, "transaction_id"], receipt["transaction_id"])
      |> Members.close(name, "integrated")
    end)
  end

  @doc "Withdraws outstanding integration if its tool call or owning team disappears."
  @spec cancel(state :: map()) :: map()
  def cancel(%{transaction: nil} = state), do: state

  def cancel(%{transaction: tx} = state) do
    # The workspace sends its terminal result before acknowledging cancellation.
    # Preserve a commit that beat the stop. The caller commits the final state
    # once all sessions are closed, without dispatching another assignment.
    Workspace.cancel(state.workspace)
    settle(state, :gen_server.receive_response(tx.request, :infinity), &Function.identity/1)
  end
end
