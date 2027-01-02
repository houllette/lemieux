if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.PlanPanel do
    @moduledoc """
    The session's plan, above the input box, while there is one in progress.

    The `todo` tool (`Lemieux.Extensions.Planning`) keeps its plan in the
    transcript as a `lemieux.plan` extension state; every change is an
    `{:entry, %{type: :extension_state}}` event carrying the whole plan. The
    screen keeps the newest one (`session_view.plan`) and draws it here: a
    long task is easier to follow as a list with the current item marked than
    as tool calls scrolling past.

    During discovery one row keeps planning and the exits visible even before
    the first task. Otherwise only open plans need a preview. A longer
    plan shows the tasks around the one in progress.

    F5 or a title click opens the full, wrapped list in `PlanInspector`.
    Alt-M minimizes this preview to one summary row; that screen-local choice
    survives plan revisions but resets when attaching to another session.
    """

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Text.Line
    alias ExRatatui.Text.Span
    alias ExRatatui.Widgets.Block
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.Extensions.Planning
    alias Lemieux.Extensions.Planning.Brief
    alias Lemieux.Extensions.Workflow
    alias Lemieux.TUI
    alias Lemieux.TUI.Art
    alias Lemieux.TUI.Flash
    alias Lemieux.TUI.Responsive
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.TeamReview
    alias Lemieux.TUI.TodoText
    alias Lemieux.TUI.ToolText
    alias Lemieux.TUI.Width

    @doc """
    Keeps the plan from an event or an entry, if it is one. Anything else
    leaves the state alone.
    """
    @spec observe(TUI.t(), term()) :: TUI.t()
    def observe(state, %{
          type: :extension_state,
          payload: %{"namespace" => "lemieux.workflow", "value" => value}
        })
        when is_map(value) do
      planning =
        if value["phase"] == "planning" and not Map.has_key?(value, "required_plan"), do: value

      state
      |> put_in([Access.key!(:session_view), :planning], planning)
      |> put_in([Access.key!(:session_view), :dismissed_plan], value["dismissed_revision"])
    end

    def observe(state, %{
          type: :extension_state,
          payload: %{"namespace" => namespace, "value" => value} = payload
        }) do
      if namespace == Planning.namespace(),
        do: put_plan(state, value, payload["revision"] || 0),
        else: state
    end

    def observe(state, _entry), do: state

    defp put_plan(state, value, revision) do
      tasks = Planning.tasks(value)
      brief = if is_map(value) and Brief.valid?(value["brief"]), do: value["brief"]
      progress = if tasks != [], do: Art.progress(Planning.progress(tasks), "todo")

      state
      |> put_in([Access.key!(:session_view), :plan], tasks)
      |> put_in([Access.key!(:session_view), :plan_brief], brief)
      |> put_in([Access.key!(:session_view), :plan_revision], revision)
      |> put_in([Access.key!(:session_view), :plan_progress], progress)
    end

    @doc "The newest plan in `entries`, as `observe/2` would have kept it."
    @spec restore(TUI.t(), [map()]) :: TUI.t()
    def restore(state, entries) do
      cleared = %{
        state
        | session_view: %{state.session_view | planning: nil, dismissed_plan: nil}
      }

      entries
      |> Enum.reduce(put_plan(cleared, nil, 0), &observe(&2, &1))
      |> put_in([Access.key!(:session_view), :plan_collapsed?], false)
    end

    @doc "The draft visible to the inspector and the team wizard, excluding earlier work."
    @spec draft(state :: TUI.t()) :: map()
    def draft(%{session_view: view}) do
      if Workflow.current_draft?(view.planning || %{}, view.plan_revision) do
        %{tasks: view.plan || [], brief: view.plan_brief, revision: view.plan_revision}
      else
        %{tasks: [], brief: nil, revision: 0}
      end
    end

    @doc false
    @spec open(state :: TUI.t()) :: TUI.t()
    def open(
          %{session_view: %{team_review: %{summary: _}}, conversation: %{busy?: false}} = state
        ),
        do: TeamReview.open(state)

    def open(%{session_view: %{planning: planning, plan_brief: brief}} = state)
        when is_map(planning) or is_map(brief),
        do: %{state | modal: %{kind: :plan, offset: 0}}

    def open(%{session_view: %{plan: [_ | _]}} = state),
      do: %{state | modal: %{kind: :plan, offset: 0}}

    def open(state), do: Flash.show(state, "no Todo List to inspect yet")

    @doc false
    @spec toggle(state :: TUI.t()) :: TUI.t()
    def toggle(state), do: update_in(state.session_view.plan_collapsed?, &not/1)

    @doc false
    @spec title_at?(state :: TUI.t(), event :: map(), panes :: map() | nil) :: boolean()
    def title_at?(state, %{x: x, y: y}, panes \\ nil) do
      case Screen.plan_area(state, panes || Screen.panes(state)) do
        %Rect{x: left, y: ^y, width: width} -> x >= left and x < left + width
        _ -> false
      end
    end

    @doc "How many rows the panel wants: `0` when there is nothing to draw."
    @spec rows(TUI.t(), non_neg_integer()) :: non_neg_integer()
    def rows(state, available) do
      case visible(state) do
        [] ->
          if state.session_view.planning, do: 1, else: 0

        tasks ->
          if state.session_view.plan_collapsed?,
            do: 1,
            else: min(length(tasks) + 3, max(div(available, 3), 3))
      end
    end

    @doc false
    @spec render(TUI.t(), Rect.t()) :: [{term(), Rect.t()}]
    def render(%{session_view: %{planning: %{}}} = state, %Rect{height: 1} = area) do
      text =
        if draft(state).tasks == [],
          do: " Planning · read-only · reply to refine · F5 inspect · /team · /plan end",
          else: " Planning · F5 review · /plan approve · /team · /plan end"

      [{%Paragraph{text: Responsive.fit(text, area.width)}, area}]
    end

    def render(state, %Rect{height: 1} = area) do
      tasks = visible(state)
      roots = Enum.filter(tasks, &is_nil(&1["parent_id"]))
      done = Enum.count(roots, &(&1["status"] == "completed"))

      text =
        " Todo List · r#{state.session_view.plan_revision} · #{done}/#{length(roots)} · F5 inspect · Alt-M expand"

      [{%Paragraph{text: Responsive.fit(text, area.width)}, area}]
    end

    def render(state, %Rect{height: height} = area) when height >= 3 do
      tasks = visible(state)
      progress? = height >= 5 and area.width >= 28 and is_nil(state.session_view.planning)
      room = height - 2 - if(progress?, do: 1, else: 0)
      theme = Screen.theme(state)

      current =
        Enum.find_index(tasks, &(&1["status"] == "in_progress" and not is_nil(&1["parent_id"]))) ||
          Enum.find_index(tasks, &(&1["status"] == "in_progress")) || 0

      start = max(min(current - div(room, 2), length(tasks) - room), 0)

      lines =
        tasks
        |> Enum.slice(start, room)
        |> Enum.map(&line(&1, theme, area.width - 4, state.session_view.planning))

      lines =
        if progress? and not is_nil(state.session_view.plan_progress) do
          {:model_art, animation, description} = state.session_view.plan_progress

          bar =
            Art.lines(animation, description, max(area.width - 4, 1), theme)
            |> Enum.at(1)

          [bar | lines]
        else
          lines
        end

      {title, footer} = captions(state.session_view, tasks, area.width)

      panel = %Paragraph{
        text: lines,
        wrap: false,
        block: %Block{
          title: title,
          titles: [%Block.Title{content: footer, position: :bottom}],
          borders: [:all],
          border_type: :rounded,
          border_style: %Style{fg: theme.text.muted},
          padding: {1, 1, 0, 0}
        }
      }

      [{panel, area}]
    end

    def render(_state, _area), do: []

    defp visible(%{session_view: %{dismissed_plan: revision, plan_revision: revision}}), do: []
    defp visible(%{session_view: %{planning: %{}}} = state), do: draft(state).tasks

    defp visible(%TUI{session_view: %{plan: tasks}}) when is_list(tasks) do
      if Enum.any?(tasks, &(&1["status"] != "completed")), do: tasks, else: []
    end

    defp visible(_state), do: []

    defp captions(%{planning: %{}, plan_revision: revision}, _tasks, _width) do
      {" Planning · read-only · r#{revision} ", " F5 review · /plan approve · /team · /plan end "}
    end

    defp captions(view, tasks, width) do
      roots = Enum.filter(tasks, &is_nil(&1["parent_id"]))
      done = Enum.count(roots, &(&1["status"] == "completed"))

      progress =
        if length(roots) != length(tasks), do: " · #{round(Planning.progress(tasks))}%", else: ""

      {title(view.plan_revision, done, length(roots), width, progress),
       " F5 inspect · Alt-M minimize "}
    end

    defp title(revision, done, total, width, progress) do
      titles = [
        " Todo List · revision #{revision} · #{done}/#{total} complete#{progress} ",
        " Todo List · r#{revision} · #{done}/#{total}#{progress} ",
        " Todo · r#{revision} · #{done}/#{total}#{progress} "
      ]

      Enum.find(titles, List.last(titles), &(Width.of(&1) <= width - 2))
    end

    @doc false
    @spec proposal(task :: map()) :: String.t()
    def proposal(task), do: if(task["parent_id"], do: "  ↳ ", else: "• ") <> task["title"]

    defp line(task, theme, width, %{}) do
      text = ToolText.one_line(proposal(task))
      Line.new([Span.new(Responsive.fit(text, width), style: %Style{fg: theme.text.plain})])
    end

    defp line(task, theme, width, nil) do
      {label, style} = TodoText.status(task["status"], theme)
      prefix = if(task["parent_id"], do: "  ↳ ", else: "") <> label <> " · "
      title = ToolText.one_line(task["title"])
      room = max(width - Width.of(prefix), 0)

      title =
        if Width.of(title) > room,
          do: elem(Width.split(title, max(room - 1, 0)), 0) <> "…",
          else: title

      Line.new([
        Span.new(prefix, style: style),
        Span.new(title, style: %Style{fg: theme.text.plain})
      ])
    end
  end
end
