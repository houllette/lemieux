defmodule Lemieux.Session.Delegation do
  @moduledoc false

  alias Lemieux.Session.Accounting
  alias Lemieux.Session.Catalog
  alias Lemieux.Session.Core
  alias Lemieux.Subagent.Group.Result, as: GroupResult
  alias Lemieux.Subagent.Result
  alias Lemieux.Transcript
  alias Lemieux.Usage

  # On resume the process has its own root id. The durable child marker
  # still applies to every coordinator a host can start with this parent.
  @doc "Rejects attempts to start nested delegation from a child session."
  @spec top_level(context :: map()) :: :ok | {:error, :delegated_parent}
  def top_level(%{id: id, root_session_id: id, delegated?: false}), do: :ok
  def top_level(_context), do: {:error, :delegated_parent}

  # The root pid and authorization callback are live authority, never
  # restored. A child's own id is only a constraint. Record it before
  # the first prompt, since a crash can leave no result envelope.
  @doc "Restores or initializes delegation state when a root session opens."
  @spec open(state :: map(), source :: :startup | :resume) :: map()
  def open(%{root_session_id: root, id: id} = state, :startup) when root != id do
    origin = %{
      "version" => 1,
      "namespace" => "lemieux.subagent.origin",
      "revision" => 1,
      "value" => %{"child_id" => id}
    }

    Core.append(%{state | delegated?: true}, {:extension_state, origin, nil})
  end

  def open(state, :startup), do: state

  def open(state, :resume) do
    if Transcript.delegated?(state.reversed_entries, state.id),
      do: %{state | delegated?: true},
      else: restore_groups(state)
  end

  # The new writer holds the parent transcript claim. Only reconcile
  # assignments made by this root with the current settlement protocol.
  # A fork or legacy import can contain spawns it never owned. Never
  # dispatch work, restore a capability or follow an external store id.
  defp restore_groups(%{id: root, reversed_entries: entries} = state) do
    settled =
      for %{type: :subagent_group_result, payload: p} <- entries,
          into: MapSet.new(),
          do: p["group_id"]

    pending =
      for %{
            type: :subagent_spawn,
            payload: %{
              "settlement_version" => 1,
              "parent_session_id" => ^root,
              "root_session_id" => ^root,
              "group_id" => id
            }
          } <- entries,
          not MapSet.member?(settled, id),
          uniq: true,
          do: id

    Enum.reduce(Enum.reverse(pending), state, &finish(&2, &1, :parent_lost))
  end

  # Commit and notify from the same process. If a group dies between
  # the store append and its acknowledgement, the observer still sees the
  # terminal event. Clearing the owner also avoids re-reading the whole
  # transcript on the first historical lookup after normal retirement.
  @doc "Updates delegation tracking for a recorded transcript event."
  @spec recorded(state :: map(), type :: atom(), payload :: map()) :: map()
  def recorded(%{subagent_access: grants} = state, type, %{"group_id" => id} = payload)
      when is_map_key(grants, id) do
    case type do
      :subagent_result ->
        publish(state, :child_finished, Map.take(payload, ~w(child_id group_id status)))

      :subagent_group_result ->
        update_in(state.subagent_access[id], &Map.delete(&1, :owner))
        |> publish(:group_finished, Map.take(payload, ~w(group_id status)))

      _other ->
        state
    end
  end

  def recorded(state, _type, _payload), do: state

  # The parent is the only writer of its own transcript. A killed coordinator
  # cannot run terminate/2, and an awaiter may observe its exit before our DOWN
  # arrives. Both paths converge here, under the same writer and monitor.
  @doc "Reconciles the tracked group with its current completion state."
  @spec reconcile(state :: map(), group_id :: String.t()) :: map()
  def reconcile(state, group_id) do
    case state.subagent_access[group_id] do
      %{owner: owner} ->
        if Process.alive?(owner), do: state, else: retire(state, group_id)

      _other ->
        state
    end
  end

  defp retire(state, id) do
    state = update_in(state.subagent_access[id], &Map.delete(&1, :owner))
    finish(state, id, :coordinator_lost)
  end

  defp finish(state, id, reason) do
    entries = Enum.filter(state.reversed_entries, &(&1.payload["group_id"] == id))
    spawns = entries |> Enum.filter(&(&1.type == :subagent_spawn)) |> Enum.reverse()

    if spawns == [] or Enum.any?(entries, &(&1.type == :subagent_group_result)) do
      state
    else
      completed =
        for entry <- entries,
            entry.type == :subagent_result,
            into: %{},
            do: {entry.payload["child_id"], entry.payload}

      {results, state} =
        Enum.map_reduce(spawns, state, &settle(&1.payload, &2, completed, reason))

      group = GroupResult.new(id, state.id, results)

      payload = GroupResult.to_map(group)

      state
      |> Core.append({:subagent_group_result, payload, nil})
      |> Accounting.checkpoint_job()
      |> recorded(:subagent_group_result, payload)
    end
  end

  defp settle(spawn, state, completed, reason) do
    case Map.fetch(completed, spawn["child_id"]) do
      {:ok, payload} ->
        {:ok, result} = Result.from_map(payload)
        {result, state}

      :error ->
        interrupted(spawn, state, reason)
    end
  end

  defp interrupted(spawn, state, reason) do
    owner = if reason == :parent_lost, do: "Parent", else: "Coordinator"

    result = %Result{
      child_id: spawn["child_id"],
      transcript_id: spawn["child_id"],
      definition_id: spawn["definition_id"],
      definition_digest: spawn["definition_digest"],
      status: :failed,
      stop_reason: Atom.to_string(reason),
      evidence: %{"status" => "incomplete"},
      model: spawn["model"],
      route: Map.get(spawn, "route", %{}),
      format: :prose,
      answer: "",
      uncertainties: ["#{owner} stopped before settlement. Work and usage may be incomplete."],
      usage:
        Map.merge(Usage.empty(), %{
          "cost_usd" => nil,
          "requests" => nil,
          "usage_reported" => false
        })
    }

    payload = Result.to_map(result) |> Map.put("group_id", spawn["group_id"])

    state =
      state
      |> Core.append({:subagent_result, payload, nil})
      |> Catalog.delegated_settled(:subagent_result)
      |> recorded(:subagent_result, payload)

    {result, state}
  end

  defp publish(state, kind, payload),
    do: Core.emit(state, {:subagent, [state.root_session_id], {kind, payload}})
end
