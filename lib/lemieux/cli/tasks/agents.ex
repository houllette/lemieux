defmodule Lemieux.CLI.Tasks.Agents do
  @moduledoc "Host projection of agent assignments; observation never becomes a control capability."
  alias Lemieux.Agent.Team
  alias Lemieux.Background.Label
  alias Lemieux.CLI.Tasks.TeamView
  alias Lemieux.Context
  alias Lemieux.Entry
  alias Lemieux.Extensions.Watches.Record
  alias Lemieux.ID.Shorthand
  alias Lemieux.Session
  alias Lemieux.Subagent
  alias Lemieux.Subagent.Access
  alias Lemieux.Subagent.Result
  alias Lemieux.Writers
  alias Lemieux.Writers.Artifact

  @doc false
  @spec rows(parent :: pid()) :: [map()]
  def rows(parent) do
    context = Session.work_context(parent, ["lemieux.writers."])
    live = live_children(parent)

    results =
      Map.new(
        Enum.filter(context.entries, &(&1.type == :subagent_result)),
        &{&1.payload["child_id"], &1}
      )

    delegates =
      context.entries
      |> Enum.filter(&(&1.type == :subagent_spawn))
      |> Enum.take(-128)
      |> Enum.map(
        &delegate(
          &1,
          results[&1.payload["child_id"]],
          live[&1.payload["child_id"]],
          context,
          parent
        )
      )

    delegates ++ writer_rows(context) ++ team_rows(parent, context.id)
  end

  @doc false
  @spec detail(parent :: pid(), row :: map()) :: map()
  def detail(parent, %{agent_type: :team} = row) do
    case Team.member_view(parent, row.name, row.agent_id) do
      {:ok, view} ->
        row
        |> Map.put(:logs, trace(view))
        |> Map.put(:instructions, team_instructions(view.member))

      {:error, :not_authorized} ->
        Map.put(row, :logs, "Agent inspection unavailable.")

      {:error, _reason} ->
        Map.put(row, :logs, row.result_text || "The original member is no longer available.")
    end
  end

  def detail(parent, %{agent_type: :delegate} = row) do
    case reference(parent, row.agent_id) do
      {:ok, ref} ->
        case Subagent.inspect(ref) do
          {:ok, snapshot} ->
            Map.put(row, :logs, trace(snapshot))

          {:error, reason} ->
            Map.put(row, :logs, "Agent inspection unavailable: #{inspect(reason)}")
        end

      _settled ->
        Map.put(row, :logs, row.result_text || "The original agent is no longer running.")
    end
  end

  def detail(parent, %{agent_type: :writer, group_id: id} = row) do
    with {:ok, %{id: ^id} = ref} <- Writers.current(parent),
         {:ok, view} <- Writers.snapshot(ref),
         writer when not is_nil(writer) <-
           Enum.find(view.writers, &(&1.transcript_id == row.agent_id)) do
      Map.put(row, :logs, writer_output(writer))
    else
      _gone -> Map.put(row, :logs, row.result_text || "No result yet.")
    end
  end

  defp writer_output(%{artifact: %Artifact{} = artifact}) do
    with {:ok, report} <- File.read(artifact.report_path),
         true <- Artifact.hash(report) == artifact.report_sha256 do
      report |> readable_answer() |> Record.text(32_000)
    else
      _unavailable -> "The original report is unavailable or its digest no longer matches."
    end
  end

  defp writer_output(%{session: session}) when is_pid(session),
    do: trace(%{session: Session.snapshot(session)})

  defp writer_output(_writer), do: "Waiting for agent activity…"

  @doc false
  @spec cancel(parent :: pid(), row :: map()) :: :ok | {:error, term()}
  def cancel(parent, %{agent_type: :team} = row),
    do: Team.cancel_member(parent, row.name, row.agent_id)

  def cancel(parent, %{agent_type: :delegate, agent_id: id}) do
    with {:ok, ref} <- reference(parent, id), do: Subagent.cancel(ref, :cancelled_from_tasks)
  end

  def cancel(parent, %{agent_type: :writer, group_id: id}) do
    case Writers.current(parent) do
      {:ok, %{id: ^id}} -> Writers.cancel_current(parent)
      {:ok, _other_batch} -> {:error, :not_running}
      error -> error
    end
  end

  @doc false
  @spec steer(parent :: pid(), row :: map(), instruction :: String.t()) :: :ok | {:error, term()}
  def steer(parent, %{agent_type: :team} = row, instruction),
    do: Team.message(parent, row.name, instruction, row.agent_id)

  def steer(parent, %{agent_type: :delegate, agent_id: id}, instruction) do
    with {:ok, ref} <- reference(parent, id), do: Subagent.steer(ref, instruction)
  end

  def steer(_parent, _row, _instruction), do: {:error, :steering_unavailable}

  defp references(parent) do
    case Subagent.current(parent) do
      {:ok, groups} -> Enum.flat_map(groups, &group_children/1)
      _gone -> []
    end
  end

  defp group_children(group) do
    case Subagent.children(group) do
      {:ok, refs} -> refs
      _denied -> []
    end
  end

  defp reference(parent, id) do
    case Enum.find(references(parent), &(&1.id == id)) do
      nil -> {:error, :not_running}
      ref -> {:ok, ref}
    end
  end

  defp live_children(parent) do
    Map.new(references(parent), fn ref ->
      value =
        case Subagent.inspect(ref, include_entries: false) do
          {:ok, snapshot} -> snapshot
          _denied -> nil
        end

      {ref.id, value}
    end)
  end

  defp delegate(spawn, result, live, context, parent) do
    payload = spawn.payload
    restricted? = is_nil(live) and restricted?(payload, parent)

    task =
      if restricted?,
        do: %{"objective" => "Restricted investigation"},
        else: payload["task"] || %{}

    status = delegate_status(live, restricted?, result, context.owners, payload["group_id"])

    row =
      base(
        payload["child_id"],
        task["objective"],
        status,
        spawn.at,
        result && result.at,
        context.id
      )

    Map.merge(row, %{
      agent_type: :delegate,
      group_id: payload["group_id"],
      role: payload["definition_id"],
      instructions: brief(task),
      statistics: statistics(restricted?, payload, result, live),
      result_text: visible_answer(restricted?, result),
      steerable?: row.running?,
      cancel_label: "Cancel agent",
      active?:
        row.active? or
          (status == "restricted" and is_nil(result) and
             Map.has_key?(context.owners, payload["group_id"]))
    })
  end

  defp visible_answer(false, %{payload: payload}), do: result_text(payload)
  defp visible_answer(_restricted, _entry), do: nil

  defp delegate_status(nil, true, _result, _owners, _id), do: "restricted"
  defp delegate_status(%{status: status}, _, _, _, _), do: Atom.to_string(status)
  defp delegate_status(_, _, %{payload: payload}, _, _), do: payload["status"]
  defp delegate_status(_, _, _, owners, id) when is_map_key(owners, id), do: "restricted"
  defp delegate_status(_, _, _, _, _), do: "unavailable"

  # A privileged transcript reader can always see its own entries. Task
  # history is a projection for operators, so applying a live inspection
  # policy there is still required once the coordinator has retired. Resume
  # cannot recover a host callback from durable data.
  defp restricted?(%{"host_authorization" => true} = payload, parent) do
    with {:ok, access} <- Session.subagent_policy(parent, payload["group_id"]),
         :ok <- Access.allow(access, :child_refs, nil),
         :ok <- Access.allow(access, :inspect, payload["child_id"]) do
      false
    else
      _denied -> true
    end
  end

  defp restricted?(_payload, _parent), do: false

  @doc "Check the live team, including unclaimed offers that have no member row."
  @spec team_settled?(parent :: pid(), info :: Session.info()) :: boolean()
  def team_settled?(parent, info) do
    # A restart must not abandon queued work or an unintegrated checkout.
    # Skip the transcript fallback for ordinary sessions and archived teams.
    with {:ok, _} <- Team.lookup(info.supervisor, info.id),
         {:ok, team} <- Team.roster(parent) do
      not Enum.any?(team["tasks"], &(&1["status"] in ~w(pending queued running))) and
        not Enum.any?(team["members"], &holds_work?/1)
    else
      {:error, :no_team} -> true
      {:error, _} -> false
    end
  end

  # An idle reader remains selectable for follow-ups. Its transcript is
  # enough to reopen it. An idle writer still owns a separate checkout.
  defp holds_work?(%{"status" => "idle", "paths" => []}), do: false
  defp holds_work?(member), do: member["status"] in ~w(running queued idle blocked)

  defp team_rows(parent, parent_id) do
    case Team.roster(parent) do
      {:ok, team} -> Enum.map(team["members"], &team_member(&1, team, parent_id))
      {:error, _} -> []
    end
  end

  # Names belong to one team. A stale row must never steer, inspect or
  # cancel a later specialist who happens to have the same name.
  defp team_member(member, team, parent_id) do
    id = member["session_id"]
    status = member["status"]
    active? = team["status"] in ~w(running paused) and status in ~w(running queued idle blocked)
    row = base(id, member["task"], status, member["started_at"], member["finished_at"], parent_id)

    Map.merge(row, %{
      id: "team:#{team["id"]}:#{id}",
      agent_type: :team,
      type_label: "Team",
      group_id: team["id"],
      name: member["name"],
      role: TeamView.role(member),
      instructions: team_instructions(member),
      statistics: TeamView.statistics(member),
      result_text: member["result"],
      status: status,
      status_label: Record.status_name(status),
      active?: active?,
      blocks_restart?: active? and holds_work?(member),
      running?: active? and status == "running",
      elapsed: if(active? or not is_nil(row.finished_at), do: row.elapsed, else: ""),
      steerable?: active?,
      cancel_label: "Stop member"
    })
  end

  defp team_instructions(member),
    do: "Session #{member["session_id"]}\n" <> TeamView.instructions(member)

  defp writer_rows(context) do
    context.entries
    |> Enum.filter(&(&1.type == :extension_state))
    |> Enum.group_by(& &1.payload["namespace"])
    |> Enum.flat_map(fn {_namespace, entries} ->
      entry = List.last(entries)
      value = entry.payload["value"]

      Enum.map(
        value["writers"] || [],
        &writer(&1, value["id"], hd(entries).at, entry.at, context.id)
      )
    end)
  end

  defp writer(writer, group_id, started, updated, parent_id) do
    agent_id = writer["transcript_id"] || "#{group_id}:#{writer["id"]}"
    finished = if writer["status"] not in ~w(starting running), do: updated

    row =
      base(
        agent_id,
        writer["task"] || "Write approved workspace paths",
        writer["status"],
        started,
        finished,
        parent_id
      )

    Map.merge(row, %{
      id: "writer:#{group_id}:#{writer["id"]}",
      name: Shorthand.of("#{group_id}:#{writer["id"]}"),
      agent_type: :writer,
      group_id: group_id,
      role: "Isolated writer",
      instructions:
        "#{writer["task"]}\n\nOwned paths:\n#{Enum.join(writer["paths"] || [], "\n")}",
      result_text: writer_result(writer),
      statistics: nil,
      steerable?: false,
      cancel_label: "Cancel writer batch"
    })
  end

  defp writer_result(%{"artifact" => artifact}) when is_map(artifact) do
    "Reviewable patch ready.\nManifest: #{artifact["manifest_path"]}"
  end

  defp writer_result(%{"error" => error}) when is_binary(error), do: error
  defp writer_result(_writer), do: nil

  defp base(id, objective, status, started, finished, parent_id) do
    status = normalize_status(status)
    running? = status in ~w(queued starting running cancelling)
    started = timestamp(started)
    finished = timestamp(finished)

    %{
      id: "agent:" <> id,
      agent_id: id,
      kind: :agent,
      type_label: "Agent",
      parent_id: nil,
      owner_id: parent_id,
      owner_label: nil,
      managed?: false,
      task_id: nil,
      watch_id: nil,
      label: Label.summary(objective),
      description: Label.summary(objective),
      name: Shorthand.of(id),
      source: "agent",
      status: status,
      status_label: Record.status_name(status),
      running?: running?,
      watching?: false,
      active?: running?,
      observation: nil,
      delivered?: not running?,
      follow_up?: false,
      target: %{},
      deadline: nil,
      summary: nil,
      url: nil,
      bytes: 0,
      command: nil,
      tracking_label: nil,
      history: [],
      started_at: started,
      finished_at: finished,
      sort_time: finished || started || "",
      elapsed: elapsed(started, finished)
    }
  end

  defp normalize_status(status) when status in ~w(ok completed ready integrated), do: "success"
  defp normalize_status("timeout"), do: "timed_out"
  defp normalize_status("budget_exhausted"), do: "budget exhausted"
  defp normalize_status(status), do: status || "unavailable"
  defp timestamp(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp timestamp(value), do: value

  defp elapsed(nil, _finished), do: ""

  defp elapsed(started, finished) do
    with {:ok, from, _} <- DateTime.from_iso8601(started),
         {:ok, to, _} <-
           DateTime.from_iso8601(finished || DateTime.to_iso8601(DateTime.utc_now())) do
      seconds = max(DateTime.diff(to, from), 0)
      if seconds < 60, do: "#{seconds}s", else: "#{div(seconds, 60)}m #{rem(seconds, 60)}s"
    else
      _ -> ""
    end
  end

  defp brief(task) do
    [
      task["objective"],
      task["challenge"],
      task["stop_when"]
      | Enum.map(~w(non_goals expected_evidence acceptance_criteria), fn key ->
          case task[key] do
            [_ | _] = values ->
              "#{String.replace(key, "_", " ")}:\n" <> Enum.map_join(values, "\n", &"• #{&1}")

            _ ->
              nil
          end
        end)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp statistics(true, _payload, _result, _live), do: nil

  defp statistics(false, payload, result, live) do
    [
      payload["model"],
      route(payload["route"]),
      meters(payload, result),
      position(live)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp route(%{"kind" => kind, "reason" => reason, "source" => source})
       when is_binary(kind) and is_binary(reason) and is_binary(source) do
    label = String.replace(reason, "_", " ")

    choice =
      case source do
        "parent" -> "parent model"
        "workspace" -> "workspace model"
        key -> key
      end

    assignment = if String.contains?(label, kind), do: label, else: "#{kind} (#{label})"
    "#{assignment} via #{choice}"
  end

  defp route(_other), do: nil

  defp meters(spawn, %{payload: result}) do
    usage = result["usage"] || %{}
    requests = usage["requests"]

    [
      if(is_integer(requests),
        do: plural(requests, "request"),
        else: retained(spawn["reserved_requests"])
      ),
      case usage["cost_usd"] do
        cost when is_number(cost) -> "$#{cost} measured"
        _ -> unknown_cost(spawn["reserved_cost_usd"])
      end,
      if(label = get_in(result, ["evidence", "status"]), do: "sources #{label}"),
      if(label = get_in(result, ["acceptance", "status"]), do: "acceptance #{label}")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp meters(spawn, nil) do
    [
      if(n = spawn["reserved_requests"], do: "#{plural(n, "request")} reserved"),
      if(cost = spawn["reserved_cost_usd"], do: "$#{cost} reserved")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp retained(n) when is_integer(n), do: "usage unknown (#{plural(n, "request")} charged)"
  defp retained(_), do: "usage unknown"

  defp unknown_cost(n) when is_number(n), do: "cost unknown ($#{n} charged to budget)"
  defp unknown_cost(_), do: "cost unknown"

  defp plural(1, label), do: "1 #{label}"
  defp plural(n, label), do: "#{n} #{label}s"

  defp position(%{session: %{context: context}}) do
    "#{Context.abbreviate(Context.cumulative(context))} tokens used · #{Context.abbreviate(context.tokens)} context"
  end

  defp position(_snapshot), do: nil

  defp result_text(payload) do
    case Result.from_map(payload) do
      {:ok, result} -> result.answer
      _invalid -> "Result unavailable"
    end
  end

  defp trace(%{result: %Result{} = result}), do: result.answer

  defp trace(%{session: %{entries: entries}}) do
    case entries
         |> Enum.take(-24)
         |> Enum.map(&entry_text/1)
         |> Enum.reject(&(String.trim(&1) == "")) do
      [] -> "Waiting for agent activity…"
      sections -> sections |> Enum.join("\n\n") |> Record.text(32_000)
    end
  end

  defp trace(_snapshot), do: "Waiting for agent activity…"

  defp entry_text(%{type: :user, payload: %{"notification_id" => "team:" <> _, "text" => task}}),
    do: "Assignment\n#{task}"

  defp entry_text(%{type: :tool_result, payload: payload}),
    do: "#{payload["name"]}\n#{payload["output"]}"

  defp entry_text(%{type: :assistant, payload: payload}) do
    (payload["content"] || [])
    |> Entry.content_text()
    |> readable_answer()
  end

  defp entry_text(_entry), do: ""

  defp readable_answer(text) do
    case JSON.decode(text) do
      {:ok, %{"report" => %{"summary" => _} = report}} ->
        report_text(report)

      {:ok, %{"answer" => answer}} when is_binary(answer) ->
        answer

      {:ok, %{"summary" => summary} = report} when is_binary(summary) ->
        report_text(report)

      _other ->
        text
    end
  end

  defp report_text(report) do
    [
      report["summary"]
      | Enum.flat_map(~w(critical_findings uncertainties), &report_section(report, &1))
    ]
    |> Enum.join("\n\n")
  end

  defp report_section(report, key) do
    case report[key] do
      [_ | _] = values ->
        [
          "#{String.replace(key, "_", " ")}:\n" <>
            Enum.map_join(values, "\n", &("• " <> finding_text(&1)))
        ]

      _empty ->
        []
    end
  end

  defp finding_text(value) when is_binary(value), do: value
  defp finding_text(value), do: JSON.encode!(value)
end
