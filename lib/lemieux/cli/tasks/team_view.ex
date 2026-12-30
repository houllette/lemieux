defmodule Lemieux.CLI.Tasks.TeamView do
  @moduledoc """
  Human views shared by the Tasks inspector and /team. A board is read
  through the host's history cursor. Looking at it never acknowledges a
  delivery on behalf of the lead or a member.
  """

  alias Lemieux.Background.Label
  alias Lemieux.CLI.Sanitize
  alias Lemieux.Usage

  @doc false
  @spec format(team :: map(), action :: atom(), options :: map() | nil) :: String.t()
  def format(team, :status, _) do
    tasks = length(team["tasks"])
    heading = join(["Team", team["mode"], team["status"], count(tasks, "task")])

    [
      heading,
      listing(team["members"], "No members yet.", &summary/1),
      totals(team["members"]),
      delivery(team["peer_messages"]),
      "/team members · /team tasks · /team board [TOPIC|@NAME] [after SEQ]",
      controls(team["status"])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  def format(team, :members, _) do
    heading = join(["Team", team["id"]])
    heading <> "\n" <> listing(team["members"], "No members yet.", &member_details/1)
  end

  def format(team, :tasks, _) do
    listing(team["tasks"], "No tasks yet.", fn task ->
      deps = task["dependencies"] || []

      join([
        task["id"],
        task["status"],
        task["owner"] || "unassigned",
        task["task"],
        if(deps != [], do: "depends on " <> Enum.join(deps, ", "))
      ])
    end)
  end

  def format(%{"messages" => []}, :board, _), do: "No matching messages."

  def format(%{"messages" => messages}, :board, opts) do
    {label, seq} =
      if opts["after"],
        do: {"Continue", List.last(messages)["seq"]},
        else: {"From the start", 0}

    command = Enum.join(Enum.reject(["/team board", filter(opts), "after", seq], &is_nil/1), " ")
    Enum.map_join(messages, "\n", &message/1) <> "\n#{label} · #{command}"
  end

  defp filter(%{"member" => name}), do: "@" <> name
  defp filter(opts), do: opts["topic"]

  defp message(item) do
    recipient = item["to"] || "##{item["topic"]}"
    kind = if item["kind"] != "message", do: item["kind"]
    join([item["seq"], "#{item["from"]} → #{recipient}", kind, item["text"]])
  end

  defp listing([], empty, _row), do: empty
  defp listing(items, _empty, row), do: Enum.map_join(items, "\n", row)

  defp member_details(member) do
    [
      join([member["name"], member["status"], role(member)]),
      join([member["session_id"], statistics(member)]),
      instructions(member)
    ]
    |> Enum.join("\n  ")
  end

  defp summary(member) do
    task = if member["task"], do: Label.summary(member["task"])
    join([member["name"], member["status"], attention(member), task])
  end

  defp attention(%{"cleanup" => "inspection_required"}), do: "Workspace inspection required"
  defp attention(%{"recovery_id" => id}) when is_binary(id), do: "Transaction inspection required"
  defp attention(%{"preserved_digest" => d}) when is_binary(d), do: "Preserved patch"
  defp attention(_), do: nil

  defp controls(status) when status in ~w(running paused) do
    "/team message NAME TEXT may wake an idle member · Tasks opens live output\n" <>
      "/team pause · /team resume · /team stop · /team orchestrate · /team swarm"
  end

  defp controls("interrupted"),
    do:
      "Queued work has stopped. Ask the lead to reopen an eligible reader by name with a new task."

  defp controls(_status), do: "History only. Ask the lead to start a new team."

  defp delivery(%{"sent" => sent, "delivered" => delivered})
       when is_integer(sent) and is_integer(delivered),
       do: "Direct peer messages · #{sent} sent · #{delivered} delivered"

  defp delivery(_), do: nil

  defp totals([]), do: nil

  defp totals(members) do
    usages = Enum.map(members, &meter(&1["usage"]))

    requests =
      if Enum.all?(usages, &is_integer(&1["requests"])), do: Enum.sum_by(usages, & &1["requests"])

    aggregate = Map.put(Usage.sum(usages), "requests", requests)
    "Member usage · " <> statistics(%{"usage" => aggregate})
  end

  # Archived members can have partial counters. Missing measurements must
  # survive the aggregate even when the other members reported their usage.
  defp meter(%{"input_tokens" => input, "output_tokens" => output} = usage)
       when is_integer(input) and is_integer(output),
       do: usage

  defp meter(usage), do: Map.put(usage || %{}, "usage_reported", false)

  @doc false
  @spec role(member :: map()) :: String.t()
  def role(member),
    do:
      join([
        member["profile"],
        member["model"],
        member["reasoning_effort"],
        if(member["independent"], do: "independent review")
      ])

  @doc false
  @spec instructions(member :: map()) :: String.t()
  def instructions(member) do
    task = Sanitize.visible(member["task"] || "Waiting for assignment.")

    case member["paths"] do
      [_ | _] = paths ->
        [
          task,
          "Owned paths",
          Enum.map_join(paths, "\n", &Sanitize.visible/1),
          if(member["cleanup"] == "inspection_required", do: "Workspace inspection required"),
          if(id = member["recovery_id"], do: join(["Transaction inspection required", id])),
          if(digest = member["preserved_digest"], do: join(["Preserved patch", digest]))
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join("\n")

      _ ->
        task
    end
  end

  @doc false
  @spec statistics(member :: map()) :: String.t()
  def statistics(member) do
    usage = member["usage"] || %{}
    estimate = if usage["cost_basis"] in ["api_equivalent", "mixed"], do: "~", else: ""

    join([
      if(n = usage["requests"], do: count(n, "request")),
      if(Usage.reported?(usage), do: tokens(usage), else: "tokens unavailable"),
      if(n = usage["cost_usd"], do: "#{estimate}$#{n}")
    ])
  end

  defp tokens(usage) do
    join([
      if(n = usage["input_tokens"], do: "#{n} in"),
      if(n = usage["output_tokens"], do: "#{n} out")
    ])
  end

  defp count(1, unit), do: "1 " <> unit
  defp count(n, unit), do: "#{n} #{unit}s"

  # One line per receipt, even if a peer sends newlines or terminal controls.
  defp join(values) do
    values
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map_join(" · ", &Sanitize.visible(to_string(&1)))
  end
end
