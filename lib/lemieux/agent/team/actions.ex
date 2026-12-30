defmodule Lemieux.Agent.Team.Actions do
  @moduledoc false

  alias Lemieux.Agent.Team.{Board, Journal, Members, Scheduler, Tasks, Workspace}

  @doc "Checks the authenticated caller again at the coordinator, independently of tool schemas."
  @spec execute(
          state :: map(),
          sender :: String.t() | :operator,
          attrs :: map(),
          writer? :: boolean()
        ) ::
          {:ok, map(), map()} | {:error, term()}
  # Keep the board available during long host checks. Direct messages
  # can start a new inference turn, so a frozen writer cannot receive
  # one until its current patch has been accepted or rolled back.
  def execute(%{transaction: %{accepted: frozen}}, _, %{"action" => "message", "to" => name}, _)
      when is_map_key(frozen, name),
      do: {:error, :integrating}

  def execute(state, _sender, %{"action" => action}, _writer?)
      when not is_nil(state.transaction) and
             action not in ~w(status inbox outbox board subscribe unsubscribe message),
      do: {:error, :integrating}

  def execute(state, "lead", %{"action" => "spawn"} = attrs, writer?) do
    attrs =
      Map.put_new_lazy(attrs, "name", fn ->
        prefix = if writer?, do: "writer", else: "member"
        Tasks.available(prefix, Map.keys(state.members))
      end)

    with {:ok, task} <- Tasks.build(state, attrs, attrs["name"]),
         {:ok, state} <- Members.open(state, attrs, writer?) do
      assigned(state, task)
    end
  end

  def execute(state, "lead", %{"action" => "assign", "name" => name} = attrs, false) do
    with {:ok, _} <- Members.identify(state, name),
         {:ok, task} <- assignment(state, attrs, name) do
      assigned(state, task)
    end
  end

  def execute(state, "lead", %{"action" => "reopen", "name" => name} = attrs, false) do
    with {:ok, task} <- Tasks.build(state, attrs, name),
         {:ok, state} <- Members.reopen(state, name) do
      assigned(state, task)
    end
  end

  def execute(state, "lead", %{"action" => "mode", "mode" => mode}, false)
      when mode in ~w(orchestrated swarm) do
    {:ok, Scheduler.commit(%{state | mode: mode}), %{"mode" => mode}}
  end

  def execute(state, sender, %{"action" => "cancel", "name" => name}, false)
      when sender in ["lead", :operator] do
    with {:ok, _} <- Members.identify(state, name) do
      state =
        state
        |> note_cancellation(sender, name)
        |> Members.close(name, "cancelled")
        |> Scheduler.commit()

      {:ok, state, %{"member" => name, "status" => "cancelled"}}
    end
  end

  def execute(state, "lead", %{"action" => "review", "name" => name} = attrs, false) do
    offset = Map.get(attrs, "offset", 0)

    with :ok <- writer_idle(state, name),
         true <- is_integer(offset) and offset >= 0,
         {:ok, page} <-
           Workspace.review(state.workspace, name, offset, Map.get(attrs, :max_bytes, 120_000)) do
      state = put_in(state, [:members, name, "reviewed"], is_binary(page["digest"]))
      {:ok, state, page}
    else
      false -> {:error, :invalid_offset}
      error -> error
    end
  end

  def execute(state, "lead", %{"action" => "offer"} = attrs, false) do
    with :ok <- swarm(state),
         {:ok, task} <- Tasks.build(state, attrs, nil) do
      message = %{
        "action" => "message",
        "kind" => "task",
        "task_id" => task["id"],
        "topic" => "team",
        "text" => "Open for claim: " <> Tasks.summary(task["task"])
      }

      live = Map.take(state.members, Map.keys(state.sessions))

      with {:ok, board, _} <-
             Board.command(state.parent, state.board, "lead", message, live) do
        state = %{state | board: board} |> Tasks.put(task) |> Scheduler.commit()
        {:ok, state, %{"task_id" => task["id"], "status" => "pending"}}
      end
    end
  end

  def execute(state, name, %{"action" => "claim", "task_id" => id}, false) when name != "lead" do
    with :ok <- swarm(state),
         false <- state.members[name]["independent"],
         {:ok, task} <- Tasks.claim(state, id, name) do
      assigned(state, task)
    else
      true -> {:error, :independent_review}
      error -> error
    end
  end

  def execute(state, sender, %{"action" => "status"}, false),
    do: {:ok, state, Journal.status(state, sender)}

  def execute(state, sender, %{"action" => action} = attrs, false)
      when action in ~w(message inbox outbox board subscribe unsubscribe) do
    live = Map.take(state.members, Map.keys(state.sessions))

    with {:ok, board, reply} <-
           Board.command(state.parent, state.board, sender, attrs, live) do
      if board.revision != state.board.revision do
        state = %{state | board: board} |> Scheduler.wake(reply["to"]) |> Scheduler.commit()
        {:ok, state, reply}
      else
        {:ok, state, reply}
      end
    end
  end

  def execute(_state, _sender, _attrs, _writer?), do: {:error, :action_not_allowed}

  # A model that cancels a task receives the tool receipt. An operator
  # can stop the last worker while the lead has a draft parked at stop.
  # There will be no report from that session to invalidate the draft.
  defp note_cancellation(state, :operator, name) do
    if state.members[name]["status"] in ~w(queued running),
      do: %{state | operator_stops: [name | state.operator_stops]},
      else: state
  end

  defp note_cancellation(state, "lead", _name), do: state

  defp swarm(%{mode: "swarm"}), do: :ok
  defp swarm(_state), do: {:error, :swarm_required}

  defp assignment(state, %{"task" => _} = attrs, name), do: Tasks.build(state, attrs, name)
  defp assignment(state, attrs, name), do: Tasks.claim(state, attrs["task_id"], name)

  defp assigned(state, task) do
    state = state |> Tasks.put(task) |> Scheduler.commit()
    name = task["owner"]
    member = state.members[name]
    assigned = Enum.find(state.tasks, &(&1["id"] == task["id"]))

    result = %{
      "task_id" => task["id"],
      "member" => name,
      "session_id" => member["session_id"],
      "model" => member["model"],
      "reasoning_effort" => member["reasoning_effort"],
      "status" => assigned["status"],
      "member_status" => member["status"],
      "mode" => state.mode
    }

    {:ok, state, result}
  end

  @doc "Checks the whole assignment queue before freezing a writer for review or integration."
  @spec writer_idle(state :: map(), name :: String.t()) :: :ok | {:error, atom()}
  def writer_idle(state, name) do
    case state.members[name] do
      %{"paths" => [_ | _], "status" => "idle"} -> :ok
      %{"paths" => [_ | _]} -> {:error, :writer_not_ready}
      _ -> {:error, :unknown_writer}
    end
  end
end
