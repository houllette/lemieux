defmodule Lemieux.Agent.Team.Journal do
  @moduledoc false

  alias Lemieux.Agent.Team.{Board, Policy, Tasks}
  alias Lemieux.JobBudget
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Usage

  @namespace "lemieux.team"
  @usage "lemieux.delegated_usage"
  @notice "lemieux.team.notice"

  @doc "A coordinator may be lost while the lead is drafting. Surface that loss once."
  @spec interruption(parent :: pid(), lead_id :: String.t()) :: :allow | {:deny, String.t()}
  def interruption(parent, lead_id) do
    with {:ok, %{revision: revision, value: %{"lead_id" => ^lead_id} = value}} <-
           Session.document(parent, @namespace),
         true <- valid?(expand(value)) and value["status"] != "stopped",
         marker = %{"id" => value["id"], "revision" => revision},
         {:ok, receipt} <- Session.document(parent, @notice),
         true <- receipt.value != marker,
         incomplete = incomplete?(parent, value),
         {:ok, _} <- Session.put_document(parent, @notice, receipt.revision, marker),
         true <- incomplete do
      reason = if value["status"] == "expired", do: "timed out", else: "was interrupted"

      {:deny,
       "The team #{reason}. Check team inbox and status for late reports or incomplete work. No work restarted automatically."}
    else
      _ -> :allow
    end
  catch
    :exit, _ -> :allow
  end

  # A report can settle the final task while the lead is still drafting.
  # Its acknowledgement lives on the board, separately from the roster.
  # Record the check even for a settled team so later prompts never need
  # to replay that board again.
  defp incomplete?(parent, value) do
    if unfinished?(value) do
      true
    else
      entries = Session.snapshot(parent).entries
      board = Board.restore(value["lead_id"], value["id"], entries)
      Board.pending(board, "lead") != [] or expired_during_work?(value, entries)
    end
  end

  defp unfinished?(value),
    do: Enum.any?(value["tasks"], &(&1["status"] in ~w(running queued pending interrupted)))

  # Expiry closes active assignments as cancelled. Distinguish those from
  # a member the operator had already cancelled on a previous turn.
  defp expired_during_work?(%{"status" => "expired", "id" => id} = value, entries) do
    prior =
      Enum.find_value(Enum.reverse(entries), fn
        %{
          type: :extension_state,
          payload: %{"namespace" => @namespace, "value" => %{"id" => ^id} = prior}
        }
        when prior != value ->
          prior

        _ ->
          nil
      end)

    valid?(expand(prior)) and unfinished?(prior)
  end

  defp expired_during_work?(_value, _entries), do: false

  @doc "Continues the lead's document revisions, even after a fork, with new live ownership."
  @spec open(parent :: pid(), lead_id :: String.t(), id :: String.t()) :: map()
  def open(parent, lead_id, id) do
    {:ok, %{revision: rev}} = Session.document(parent, @namespace)
    {:ok, %{revision: charges}} = Session.document(parent, @usage)
    board = Board.restore(lead_id, id, Session.snapshot(parent).entries)
    %{revision: rev, charges: charges, board: board}
  end

  @doc "Serializes data only. A restored checkpoint never authorizes new work."
  @spec save(state :: map()) :: map()
  def save(state) do
    state = %{state | revision: state.revision + 1}
    roster = view(state)

    case persist(state, roster) do
      {:ok, _} -> state
      {:error, :document_too_large} -> save_brief(state, roster)
    end
  end

  defp persist(state, roster),
    do: Session.put_document(state.parent, @namespace, state.revision - 1, roster)

  # Six 48-byte prerequisites repeated on 128 tasks can consume most of a
  # document. Task order is stable, so use earlier row numbers for the
  # oversized checkpoint only. Keep identities, scopes and receipts intact.
  defp save_brief(state, roster) do
    members = Enum.map(roster["members"], &Map.drop(&1, ["result", "task"]))
    indices = roster["tasks"] |> Enum.map(& &1["id"]) |> Enum.with_index() |> Map.new()

    tasks =
      for task <- roster["tasks"] do
        refs = Enum.map(task["dependencies"], &Map.fetch!(indices, &1))
        %{task | "dependencies" => refs, "task" => preview(task["task"])}
      end

    brief =
      Map.merge(roster, %{
        "members" => members,
        "tasks" => tasks,
        "brief" => true,
        "indexed_dependencies" => true
      })

    {:ok, _} = persist(state, brief)
    state
  end

  defp preview(text) do
    snippet =
      if byte_size(text) <= 24,
        do: text,
        else: Lemieux.Tool.sanitize(binary_part(text, 0, 18)) <> "…"

    # Bound encoded bytes too. A control byte can occupy six on the wire.
    if byte_size(JSON.encode!(snippet)) <= 26, do: snippet, else: "…"
  end

  # A checkpoint can come from an imported transcript. Check earlier
  # references for both encodings. A missing or forward dependency becomes
  # nil, rejected by task?/1 before any reader can reopen.
  defp expand(%{"tasks" => tasks} = saved) when is_list(tasks) do
    if length(tasks) <= Tasks.max_tasks() do
      indexed? = saved["indexed_dependencies"] == true
      {restored, _} = Enum.map_reduce(tasks, %{}, &expand_task(&1, &2, indexed?))
      Map.delete(%{saved | "tasks" => restored}, "indexed_dependencies")
    end
  end

  defp expand(_), do: nil

  defp expand_task(%{"id" => id, "dependencies" => refs} = task, ids, indexed?)
       when is_list(refs) and length(refs) <= 6 do
    key = if indexed?, do: map_size(ids), else: id
    deps = Enum.map(refs, &Map.get(ids, &1))
    {%{task | "dependencies" => deps}, Map.put(ids, key, id)}
  end

  defp expand_task(_, ids, _), do: {nil, ids}

  @doc "Projects the latest run. A lost owner is distinct from a successful completion."
  @spec history(parent :: pid(), filters :: map()) :: {:ok, map()} | {:error, atom()}
  def history(parent, filters) do
    with {:ok, value} <- roster(parent) do
      board = Board.restore(value["lead_id"], value["id"], Session.snapshot(parent).entries)
      {:ok, Map.put(value, "messages", Board.history(board, filters))}
    end
  end

  @doc "Reads only the most recent team checkpoint."
  @spec roster(parent :: pid()) :: {:ok, map()} | {:error, :no_team}
  def roster(parent) do
    lead_id = Session.id(parent)

    with {:ok, %{value: %{"lead_id" => ^lead_id, "id" => _id} = value}} <-
           Session.document(parent, @namespace),
         restored = expand(value),
         true <- valid?(restored) do
      {:ok, offline(restored)}
    else
      _ -> {:error, :no_team}
    end
  end

  defp valid?(%{
         "id" => id,
         "members" => members,
         "tasks" => tasks,
         "mode" => mode,
         "status" => status
       })
       when is_list(members) and is_list(tasks) do
    Policy.name?(id) and mode in ~w(swarm orchestrated) and
      status in ~w(running paused stopped interrupted expired) and
      length(members) <= 8 and Enum.all?(members, &member?/1) and
      Enum.all?(tasks, &task?/1)
  end

  defp valid?(_), do: false

  defp member?(%{"name" => name, "session_id" => id, "paths" => paths, "usage" => usage} = m)
       when is_list(paths) and is_map(usage) do
    Policy.name?(name) and Policy.name?(id) and is_boolean(m["independent"]) and
      Enum.all?(paths, &is_binary/1) and
      m["status"] in ~w(queued running idle blocked cancelled failed closed integrated interrupted) and
      Enum.all?(
        ~w(task model profile reasoning_effort started_at finished_at result cleanup recovery_id preserved_digest),
        &optional_text?(m[&1])
      ) and
      Enum.all?(
        ~w(requests input_tokens output_tokens cost_usd),
        &(is_nil(usage[&1]) or is_number(usage[&1]))
      )
  end

  defp member?(_), do: false
  defp optional_text?(value), do: is_nil(value) or is_binary(value)

  defp task?(%{"id" => id, "task" => text, "owner" => owner, "dependencies" => deps} = task)
       when is_list(deps) and is_binary(text) do
    Policy.name?(id) and (is_nil(owner) or Policy.name?(owner)) and
      Enum.all?(deps, &Policy.name?/1) and
      task["status"] in ~w(pending queued running reported blocked failed cancelled integrated interrupted)
  end

  defp task?(_), do: false

  @doc "Observes the last run without activating an archived child or leaking peer DMs."
  @spec observe(parent :: pid(), attrs :: map()) :: {:ok, map()} | {:error, term()}
  def observe(parent, %{"action" => action}) when action in ~w(status wait), do: roster(parent)

  def observe(parent, %{"action" => action} = attrs) when action in ~w(inbox outbox board) do
    with {:ok, value} <- roster(parent),
         board = Board.restore(value["lead_id"], value["id"], Session.snapshot(parent).entries),
         {:ok, _, page} <- Board.command(parent, board, "lead", attrs, %{}) do
      {:ok, page}
    end
  end

  def observe(_parent, _attrs), do: {:error, :no_team}

  defp offline(%{"status" => status} = value) when status in ~w(running paused) do
    value
    |> Map.put("status", "interrupted")
    |> Map.update!("members", &interrupt(&1, ~w(queued running idle blocked)))
    |> Map.update!("tasks", &interrupt(&1, ~w(pending queued running)))
  end

  defp offline(value), do: value

  defp interrupt(records, statuses) do
    Enum.map(records, fn record ->
      if record["status"] in statuses, do: Map.put(record, "status", "interrupted"), else: record
    end)
  end

  @doc "Builds the host view. Only humans get the all-audiences board."
  @spec snapshot(state :: map(), filters :: map()) :: map()
  def snapshot(state, filters),
    do: Map.put(view(state), "messages", Board.history(state.board, filters))

  @doc "Do not leak private results or competing hypotheses to a peer via status."
  @spec status(state :: map(), name :: String.t()) :: map()
  def status(state, "lead"), do: view(state)

  def status(state, name) do
    value = Map.delete(view(state), "peer_messages")

    if state.members[name]["independent"] do
      # A self-check consumes a request. Returning that counter here
      # would make every identical status poll look like new evidence.
      member = Map.take(state.members[name], ~w(name status profile))

      %{
        value
        | "members" => [member],
          "tasks" => Enum.filter(value["tasks"], &(&1["owner"] == name))
      }
    else
      members =
        for m <- value["members"], not m["independent"], do: Map.take(m, ~w(name status profile))

      tasks = Enum.reject(value["tasks"], &get_in(state.members, [&1["owner"], "independent"]))
      %{value | "members" => members, "tasks" => tasks}
    end
  end

  defp view(state) do
    %{
      "id" => state.id,
      "lead_id" => state.lead_id,
      "revision" => state.revision,
      "board_revision" => state.board.revision,
      "peer_messages" => state.board.peer_messages,
      "mode" => state.mode,
      "status" => state.status,
      "members" => state.members |> Map.values() |> Enum.sort_by(& &1["name"]),
      "tasks" =>
        Enum.map(state.tasks, &Map.update!(&1, "task", fn text -> Tasks.summary(text) end))
    }
  end

  @doc "Stores one usage receipt per billed child entry. Repeated status reports are free."
  @spec usage(state :: map(), name :: String.t(), entry :: Lemieux.Entry.t()) :: map()
  def usage(state, name, %{usage: usage} = entry) when is_map(usage) do
    pending = Map.get(state.unmetered, name, [])
    request_id = usage["request_id"] || entry.payload["request_id"] || List.first(pending)

    state
    |> put_in([:unmetered, name], List.delete(pending, request_id))
    |> charge(name, entry.id, usage)
  end

  def usage(state, name, %{type: :request, payload: %{"id" => request_id}}) do
    state
    |> update_in([:members, name, "usage", "requests"], &(&1 + 1))
    |> update_in([:unmetered, name], &[request_id | &1 || []])
  end

  def usage(state, _name, _entry), do: state

  @doc "An interrupted or unmetered dispatch cannot be counted as a free request."
  @spec settle(state :: map(), name :: String.t()) :: map()
  def settle(state, name) do
    {missing, pending} = Map.pop(state.unmetered, name, [])
    unknown = %{"cost_usd" => nil, "usage_reported" => false}
    state = %{state | unmetered: pending}

    if Process.alive?(state.parent),
      do: Enum.reduce(missing, state, &charge(&2, name, &1, unknown)),
      else: state
  end

  defp charge(state, name, entry_id, usage) do
    id = state.members[name]["session_id"]

    value = %{
      "session_id" => id,
      "entry_id" => entry_id,
      "usage" => Usage.add(Usage.empty(), usage)
    }

    {:ok, _} = Session.put_document(state.parent, @usage, state.charges, value)

    Session.publish_subagent_event(
      state.parent,
      {:subagent, [state.lead_id, id], {:usage, usage}}
    )

    state
    |> Map.update!(:charges, &(&1 + 1))
    |> update_in([:members, name, "usage"], fn current ->
      Usage.add(current, usage) |> Map.put("requests", current["requests"])
    end)
  end

  @doc "Cancellation may overtake committed entries waiting in this coordinator's mailbox."
  @spec reconcile(state :: map(), name :: String.t()) :: map()
  def reconcile(state, name) do
    member = state.members[name]

    with true <- member["status"] == "running" and Process.alive?(state.parent),
         # The worker is down. A ledger snapshot reconciles its reservation
         # even if the monitor signal is still in flight. Otherwise a resume
         # sees an active request and discards the known request count.
         :ok = JobBudget.checkpoint(state.job_budget),
         {:ok, entries} <- Store.read(state.store, member["session_id"]) do
      through = Map.get(state.observed, name, -1)

      entries
      |> Enum.drop_while(&(&1.seq <= through))
      |> Enum.reduce(state, &usage(&2, name, &1))
    else
      _ -> state
    end
  end
end
