defmodule Lemieux.Extensions.Team.Status do
  @moduledoc false

  alias Lemieux.Agent.Team.Policy
  alias Lemieux.Session

  @doc "Shows launch settings when a lead has no active or archived team yet."
  @spec initial(settings :: map(), session :: pid()) :: map()
  def initial(settings, session) do
    context = Session.delegation_context(session)

    %{
      "status" => "not_started",
      "mode" => settings["mode"],
      "lead_model" => context.model,
      "member_model" => Policy.selection(settings, context),
      "members" => [],
      "tasks" => [],
      "next" => "Use spawn with a concrete task. Use team_write for isolated writers if offered."
    }
  end

  @doc "Narrows an already audience-filtered tool result. Recovery receipts stay with the host."
  @spec project(result :: map(), attrs :: map(), limit :: pos_integer(), role :: atom()) :: map()
  def project(result, %{"action" => action} = attrs, limit, role)
      when action in ["status", "wait"] do
    name = attrs["name"]
    id = attrs["task_id"]

    tasks =
      for task <- result["tasks"],
          is_nil(name) or task["owner"] == name,
          is_nil(id) or task["id"] == id,
          do: task

    owners = Enum.map(tasks, & &1["owner"])

    members =
      for member <- result["members"],
          is_nil(name) or member["name"] == name,
          is_nil(id) or member["name"] in owners,
          do: Map.delete(member, "receipt")

    page = activity(%{result | "members" => members, "tasks" => tasks}, role, result["tasks"])
    if byte_size(JSON.encode!(page)) <= limit, do: page, else: summary(page)
  end

  def project(result, _attrs, _limit, _role), do: result

  # A live coordinator stays "running" between assignments. That describes
  # its lifetime, but repeated checks of settled work must count towards the
  # session's no-progress guard. A timed-out wait also covers integration,
  # which can run while the writers themselves are already idle.
  # A narrowed view may show only a queued member. It can advance as
  # another task finishes, even when that task is outside the filter.
  defp activity(%{"status" => "running"} = page, :lead, all_tasks) do
    waiting? = Enum.any?(page["tasks"], &(&1["status"] in ~w(running queued)))

    if page["timed_out"] == true or (waiting? and running?(all_tasks)),
      do: page,
      else: %{page | "status" => "idle"}
  end

  defp activity(page, :lead, _), do: page

  # Only the lead can wait. A peer always sees itself running, so exposing
  # that lifecycle as the tool's status disables its own repetition guard.
  defp activity(page, _member, _) do
    {status, page} = Map.pop!(page, "status")
    Map.put(page, "team_status", status)
  end

  defp running?(tasks), do: Enum.any?(tasks, &(&1["status"] == "running"))

  @doc "Whether the projected lead page shows progress, including while a paused team drains."
  @spec in_progress?(page :: map()) :: boolean()
  def in_progress?(%{"status" => "running"}), do: true

  def in_progress?(%{"status" => "paused"} = page),
    do: page["timed_out"] == true or running?(page["tasks"])

  def in_progress?(_), do: false

  defp summary(page) do
    page
    |> Map.put("partial", true)
    |> Map.put("hint", "Use status with a task_id for details.")
    |> Map.update!("members", &select(&1, ~w(name status profile task_id)))
    |> Map.update!("tasks", &select(&1, ~w(id status owner)))
  end

  defp select(entries, keys), do: Enum.map(entries, &Map.take(&1, keys))
end
