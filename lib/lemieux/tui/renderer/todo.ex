if Code.ensure_loaded?(ExRatatui.CodeBlock) do
  defmodule Lemieux.TUI.Renderer.Todo do
    @moduledoc """
    A todo revision as a readable checklist. The persistent panel follows the
    newest plan; these receipts retain the revisions that led to it. Prefer
    structured plan data, with a text fallback for older saved transcripts.
    """
    @behaviour Lemieux.TUI.Renderer

    alias Lemieux.Extensions.Planning
    alias Lemieux.Extensions.Planning.Brief
    alias Lemieux.TUI.{Responsive, ToolText}

    @impl Lemieux.TUI.Renderer
    def call(%{id: id, arguments: %{"brief" => _}}, _exploring?),
      do: [ToolText.heading(id, :todo, "Plan draft")]

    def call(%{id: id}, _exploring?), do: [ToolText.heading(id, :todo, "Todo List:")]

    @impl Lemieux.TUI.Renderer
    def result(%{id: id}, %{payload: payload, output: output}, _theme) do
      case payload["structured_content"] do
        %{"revision" => revision, "plan" => %{"tasks" => tasks} = plan} = data
        when is_integer(revision) and is_list(tasks) ->
          tasks = Planning.tasks(plan)
          brief = if Brief.valid?(plan["brief"]), do: plan["brief"]

          if draft?(data, brief, tasks) do
            draft(id, revision, brief, tasks)
          else
            checklist(id, revision, tasks)
          end

        _ ->
          case legacy(output) do
            {:ok, revision, tasks} -> checklist(id, revision, tasks)
            :unknown -> {:output, output}
          end
      end
    end

    defp draft?(%{"draft" => draft}, _, _), do: draft == true

    # Early discovery receipts stored only the brief and task list.
    defp draft?(_, brief, tasks),
      do: brief != nil and Enum.all?(tasks, &(&1["status"] == "pending"))

    defp draft(id, revision, brief, tasks) do
      steps =
        case Enum.count(tasks, &is_nil(&1["parent_id"])) do
          0 -> ""
          1 -> "1 proposed step · "
          count -> "#{count} proposed steps · "
        end

      heading = ToolText.heading(id, :todo, "Plan draft", "· r#{revision} · #{steps}F5 review")

      details =
        for line <- Brief.lines(brief, :filled),
            row <- ToolText.detail(id, Responsive.fit(ToolText.one_line(line), 120)),
            do: row

      {:replace, [heading | details]}
    end

    defp checklist(id, revision, tasks) do
      roots = Enum.filter(tasks, &is_nil(&1["parent_id"]))
      done = Enum.count(roots, &(&1["status"] == "completed"))

      progress =
        if length(roots) != length(tasks),
          do: " · #{round(Planning.progress(tasks))}%",
          else: ""

      heading =
        ToolText.heading(
          id,
          :todo,
          "Todo List:",
          "revision #{revision} · #{done}/#{length(roots)} complete#{progress}"
        )

      rows =
        Enum.map(
          tasks,
          &{:todo_item, id, &1["status"],
           if(&1["parent_id"], do: "↳ ", else: "") <> ToolText.one_line(&1["title"])}
        )

      rows = if rows == [], do: ToolText.detail(id, "No tasks"), else: rows
      {:replace, [heading | rows]}
    end

    defp legacy(output) do
      case String.split(output, "\n") do
        ["Plan revision " <> revision | lines] ->
          with {revision, ""} <- Integer.parse(revision),
               tasks when is_list(tasks) <- legacy_tasks(lines) do
            {:ok, revision, tasks}
          else
            _invalid -> :unknown
          end

        _unknown ->
          :unknown
      end
    end

    defp legacy_tasks(lines) do
      Enum.reduce_while(lines, [], fn line, tasks ->
        case Regex.run(~r/^\S+ \[(pending|in_progress|completed|deleted)\] (.*)$/, line) do
          [_, "deleted", _title] -> {:cont, tasks}
          [_, status, title] -> {:cont, [%{"status" => status, "title" => title} | tasks]}
          _unknown -> {:halt, :unknown}
        end
      end)
      |> case do
        tasks when is_list(tasks) -> Enum.reverse(tasks)
        :unknown -> :unknown
      end
    end
  end
end
