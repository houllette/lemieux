defmodule Lemieux.Agent.Team.Scheduler do
  @moduledoc false

  alias Lemieux.Agent.Team.{Board, Journal, Members, Policy, Recovery, Tasks}
  alias Lemieux.Entry
  alias Lemieux.Session
  alias Lemieux.Tool

  @doc "Keeps the lead cancellable while work is active, releasing it at idle boundaries."
  @spec active?(state :: map()) :: boolean()
  def active?(state), do: Tasks.running(state) > 0 or not is_nil(state.transaction)

  @doc "Commit an assignment before dispatching. Lost owners never replay prompts on recovery."
  @spec commit(state :: map()) :: map()
  def commit(state) do
    state = Tasks.refresh(state)

    case Tasks.next(state) do
      nil -> state |> ownership() |> Journal.save()
      task -> state |> run(task) |> commit()
    end
  end

  @doc "Check all queued owners before releasing the hold, including those waiting for a slot."
  @spec authorize_resume(state :: map()) :: :ok | {:error, :not_authorized}
  def authorize_resume(state) do
    owners = for task <- state.tasks, task["status"] == "queued", uniq: true, do: task["owner"]

    if Enum.all?(owners, &(authorize_dispatch(state, &1) == :ok)),
      do: :ok,
      else: {:error, :not_authorized}
  end

  defp authorize_dispatch(state, name) do
    member = state.members[name]

    Policy.authorize(state.policy, :dispatch, %{
      parent: state.parent,
      name: name,
      profile: member["profile"],
      paths: member["paths"],
      tools: state.grants[name]
    })
  end

  defp run(state, task) do
    name = task["owner"]
    member = state.members[name]

    # A queued follow-up may outlive the grant that admitted it. Keep
    # the last report, reader receipt and patch review until dispatch.
    case authorize_dispatch(state, name) do
      {:error, _} when is_map_key(member, "task_id") ->
        %{state | status: "paused"}

      grant ->
        state = start_task(state, task)

        with :ok <- grant,
             true <- Policy.remaining(state.policy) != 0,
             :ok <- dispatch(state, task) do
          state
        else
          _error -> finish(state, name, :dispatch_failed)
        end
    end
  end

  defp start_task(state, task) do
    state
    |> Tasks.put(%{task | "status" => "running"})
    |> update_in([:members, task["owner"]], fn m ->
      m
      |> Map.drop(["receipt", "reviewed"])
      |> Map.merge(%{
        "status" => "running",
        "task" => Tasks.summary(task["task"]),
        "task_id" => task["id"],
        "result" => nil
      })
    end)
    |> ownership()
    |> Journal.save()
  end

  @doc "Correlates a rejected notification with the assignment that currently holds the slot."
  @spec notification_id(team_id :: String.t(), task_id :: String.t()) :: String.t()
  def notification_id(team_id, task_id), do: "team:#{team_id}:task:#{task_id}"

  defp dispatch(state, task) do
    event = %{"id" => notification_id(state.id, task["id"]), "text" => brief(state, task)}

    # This is a new assignment, even when it wakes an idle specialist.
    # Only its per-prompt turn counter resets. The session keeps all spend.
    Session.deliver_notification(state.sessions[task["owner"]], event, follow_up: true)
  catch
    :exit, _ -> {:error, :member_unavailable}
  end

  # Topic membership starts when a worker joins. Give a new peer the
  # current offers separately so it can claim one without polling history.
  defp brief(%{mode: "swarm"} = state, task) do
    member = state.members[task["owner"]]

    offers =
      for t <- state.tasks,
          t["status"] == "pending",
          do: %{"task_id" => t["id"], "task" => Tasks.summary(t["task"])}

    if offers != [] and not member["independent"] and member["usage"]["requests"] == 0 do
      task["task"] <>
        "\n\nOptional swarm offers. Use team claim by task_id for a separate assignment.\n" <>
        JSON.encode!(Enum.take(offers, 6))
    else
      task["task"]
    end
  end

  defp brief(_state, task), do: task["task"]

  defp ownership(state) do
    case {active?(state), state.registered?} do
      {true, false} ->
        :ok = Session.register_work_owner(state.parent, state.id, self())
        %{state | registered?: true}

      {false, true} ->
        # Detach is the host's shutdown path. Leave any queued input
        # available for inspection without starting another provider call.
        follow_ups = if state.status == "interrupted", do: :defer, else: :drain
        :ok = Session.unregister_work_owner(state.parent, state.id, self(), follow_ups)
        %{state | registered?: false}

      _ ->
        state
    end
  end

  @doc "Tracks only the latest assistant answer, never private thinking or tool output."
  @spec answer(state :: map(), name :: String.t(), entry :: Entry.t()) :: map()
  # A successful provider stop may contain no assistant entry. Discard
  # a previous tool preamble or draft when the next request starts.
  def answer(state, name, %{type: :request, payload: %{"kind" => "turn"}}),
    do: %{state | answers: Map.delete(state.answers, name)}

  def answer(state, _name, %{type: :assistant, payload: %{"partial" => true}}), do: state

  def answer(state, name, %{type: :assistant, payload: %{"content" => content}})
      when is_list(content),
      do: put_in(state, [:answers, name], Entry.content_text(content))

  def answer(state, _name, _entry), do: state

  @doc "Completes one assignment and sends a bounded report directly to the lead."
  @spec finish(state :: map(), name :: String.t(), reason :: term()) :: map()
  def finish(state, name, reason) do
    member = state.members[name]
    task = Enum.find(state.tasks, &(&1["id"] == member["task_id"]))
    {text, outcome} = outcome(reason, state.answers[name])

    message = %{
      "action" => "message",
      "to" => "lead",
      "task_id" => task["id"],
      "text" => text,
      "kind" => if(outcome == "reported", do: "result", else: "blocked")
    }

    {:ok, board, _} = Board.command(state.parent, state.board, name, message, state.members)

    state =
      %{state | board: board, answers: Map.delete(state.answers, name)}
      |> Tasks.put(%{task | "status" => outcome})
      |> put_in([:members, name, "result"], Tasks.summary(text))

    if outcome == "reported" do
      state
      |> Journal.settle(name)
      |> put_in([:members, name, "status"], "idle")
      |> Recovery.checkpoint(name)
      |> wake(name)
    else
      Members.close(state, name, "failed")
    end
  end

  defp outcome(:stop, text) do
    if is_binary(text) and String.trim(text) != "",
      do: {report(text), "reported"},
      else: {"Member finished without a report.", "failed"}
  end

  defp outcome({:budget, %{kind: :requests}}, _),
    do: {"Member or shared job reached its request limit.", "failed"}

  defp outcome({:budget, _}, _),
    do: {"Member or shared job reached a cost limit or could not estimate cost.", "failed"}

  defp outcome(reason, _) when is_atom(reason), do: {"Member ended with #{reason}.", "failed"}
  defp outcome(_reason, _), do: {"Member failed.", "failed"}

  defp report(text) do
    text = Tool.truncate(text, 3_900)
    # A control byte can occupy six bytes on the JSON wire.
    if byte_size(JSON.encode!(text)) > 14_000, do: Tool.truncate(text, 2_000), else: text
  end

  @doc "A missing session cannot leave an occupied slot, a stale grant or a silent waiter."
  @spec lost(state :: map(), name :: String.t()) :: map()
  def lost(state, name) do
    case state.members[name]["status"] do
      "running" -> finish(state, name, :member_lost)
      _ -> Members.close(state, name, "failed")
    end
  end

  @doc "A directed question can wake an idle worker. Broadcasts never fan out inference."
  @spec wake(state :: map(), name :: String.t() | nil) :: map()
  def wake(state, name) do
    count = Map.get(state.wakes, name, 0)

    if get_in(state.members, [name, "status"]) == "idle" and
         count < state.policy.settings["max_wakes"] and
         not Enum.any?(state.tasks, &(&1["owner"] == name and &1["status"] == "queued")) and
         Board.directed?(state.board, name) do
      attrs = %{
        "task" => "Read your new direct messages and respond to the request within your scope."
      }

      # The message is already in the inbox. A refused automatic wake
      # must not consume an assignment or retire the previous session.
      with {:ok, task} <- Tasks.build(state, attrs, name),
           :ok <- authorize_dispatch(state, name) do
        state |> Tasks.put(task) |> put_in([:wakes, name], count + 1)
      else
        _ -> state
      end
    else
      state
    end
  end
end
