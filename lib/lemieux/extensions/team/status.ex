defmodule Lemieux.Extensions.Team.Status do
  @moduledoc false

  @doc "Narrows an already audience-filtered tool result. Recovery receipts stay with the host."
  @spec project(result :: map(), attrs :: map(), limit :: pos_integer()) :: map()
  def project(result, %{"action" => action} = attrs, limit) when action in ["status", "wait"] do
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

    page = %{result | "members" => members, "tasks" => tasks}
    if byte_size(JSON.encode!(page)) <= limit, do: page, else: summary(page)
  end

  def project(result, _attrs, _limit), do: result

  defp summary(page) do
    page
    |> Map.put("partial", true)
    |> Map.put("hint", "Use status with a task_id for details.")
    |> Map.update!("members", &select(&1, ~w(name status profile task_id)))
    |> Map.update!("tasks", &select(&1, ~w(id status owner)))
  end

  defp select(entries, keys), do: Enum.map(entries, &Map.take(&1, keys))
end
