defmodule Lemieux.Agent.Team.Tasks do
  @moduledoc false

  alias Lemieux.Agent.Team.Policy
  alias Lemieux.Tool

  @done ~w(reported integrated)
  @failed ~w(failed blocked cancelled interrupted)

  @doc "Maximum task graph that fits a complete team checkpoint."
  @spec max_tasks() :: pos_integer()
  def max_tasks, do: 128

  @doc "Only earlier tasks can be prerequisites, so a claim cannot introduce a cycle."
  @spec build(state :: map(), attrs :: map(), owner :: String.t() | nil) ::
          {:ok, map()} | {:error, atom()}
  def build(state, attrs, owner) do
    deps = Map.get(attrs, "dependencies", [])
    statuses = Map.new(state.tasks, &{&1["id"], &1["status"]})
    ids = Map.keys(statuses)
    id = Map.get_lazy(attrs, "task_id", fn -> available("t", ids) end)

    cond do
      length(state.tasks) >= state.policy.settings["max_tasks"] ->
        {:error, :task_limit}

      not Policy.name?(id) or id in ids ->
        {:error, :invalid_task_id}

      not Policy.text?(attrs["task"], 8192) ->
        {:error, :invalid_task}

      not valid_dependencies?(deps, ids) ->
        {:error, :invalid_dependencies}

      # Do not advertise an unclaimable offer or allocate a member to it.
      # refresh/1 handles prerequisites that fail after admission.
      blocked?(deps, statuses) ->
        {:error, :blocked_dependency}

      true ->
        {:ok,
         %{
           "id" => id,
           "task" => attrs["task"],
           "owner" => owner,
           "status" => if(owner, do: "queued", else: "pending"),
           "dependencies" => deps
         }}
    end
  end

  defp valid_dependencies?(deps, ids),
    do: is_list(deps) and length(deps) <= 6 and deps -- ids == []

  defp blocked?(deps, statuses), do: Enum.any?(deps, &(statuses[&1] in @failed))

  @doc "Chooses a free label even when a previous assignment used a custom name."
  @spec available(prefix :: String.t(), ids :: [String.t()]) :: String.t()
  def available(prefix, ids) do
    Enum.find_value(1..(length(ids) + 1), fn number ->
      name = prefix <> Integer.to_string(number)
      if name not in ids, do: name
    end)
  end

  @doc "A single coordinator turn both tests and changes ownership."
  @spec claim(state :: map(), id :: String.t(), owner :: String.t()) ::
          {:ok, map()} | {:error, atom()}
  def claim(state, id, owner) do
    case Enum.find(state.tasks, &(&1["id"] == id)) do
      nil ->
        {:error, :unknown_task}

      %{"status" => "pending"} = task ->
        {:ok, %{task | "owner" => owner, "status" => "queued"}}

      %{"status" => "blocked"} ->
        {:error, :blocked_dependency}

      _ ->
        {:error, :already_claimed}
    end
  end

  @doc "Stores a new or claimed task in stable creation order."
  @spec put(state :: map(), task :: map()) :: map()
  def put(state, task) do
    case Enum.find_index(state.tasks, &(&1["id"] == task["id"])) do
      nil -> %{state | tasks: state.tasks ++ [task]}
      index -> %{state | tasks: List.replace_at(state.tasks, index, task)}
    end
  end

  @doc "Propagates failed prerequisites in topological order and updates the next assignment."
  @spec refresh(state :: map()) :: map()
  def refresh(state) do
    {tasks, _} =
      Enum.map_reduce(state.tasks, %{}, fn task, statuses ->
        blocked =
          task["status"] in ~w(pending queued) and blocked?(task["dependencies"], statuses)

        next = if blocked, do: %{task | "status" => "blocked"}, else: task
        {next, Map.put(statuses, next["id"], next["status"])}
      end)

    members =
      Map.new(state.members, fn {name, member} ->
        next = Enum.find(tasks, &(&1["owner"] == name and &1["status"] == "queued"))
        {name, refresh_member(member, next)}
      end)

    %{state | tasks: tasks, members: members}
  end

  defp refresh_member(%{"status" => status} = member, task)
       when status in ~w(queued idle blocked) and is_map(task),
       do: Map.merge(member, %{"status" => "queued", "task" => summary(task["task"])})

  defp refresh_member(%{"status" => "queued"} = member, nil),
    do: %{member | "status" => "blocked"}

  defp refresh_member(member, _task), do: member

  @doc "Finds runnable work without holding a slot for an unmet dependency."
  @spec next(state :: map()) :: map() | nil
  def next(%{status: "running"} = state) do
    if running(state) < state.policy.settings["max_active"] do
      done = for t <- state.tasks, t["status"] in @done, do: t["id"]

      Enum.find(state.tasks, fn t ->
        t["status"] == "queued" and t["dependencies"] -- done == [] and
          get_in(state.members, [t["owner"], "status"]) == "queued"
      end)
    end
  end

  def next(_state), do: nil

  @doc "Counts occupied inference slots."
  @spec running(state :: map()) :: non_neg_integer()
  def running(state), do: Enum.count(state.members, fn {_, m} -> m["status"] == "running" end)

  @doc "Finishes all work held by a lost session, including queued follow-ups."
  @spec abandon(state :: map(), owner :: String.t(), status :: String.t()) :: map()
  def abandon(state, owner, status) do
    tasks =
      Enum.map(state.tasks, fn
        %{"owner" => ^owner, "status" => previous} = task
        when previous in ~w(running queued reported) ->
          if previous != "reported" or status == "integrated",
            do: %{task | "status" => status},
            else: task

        task ->
          task
      end)

    %{state | tasks: tasks}
  end

  @doc "Bounds summaries without changing what the assignee receives."
  @spec summary(text :: String.t()) :: String.t()
  def summary(text) do
    summary = Tool.truncate(text, 240)
    if byte_size(JSON.encode!(summary)) > 480, do: Tool.truncate(text, 64), else: summary
  end
end
