if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TeamSetup.View do
    @moduledoc """
    A question panel with a searchable catalog and an explicit planning action.
    Only visible model rows are drawn. Mouse targets use the same rectangles.
    """

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Widgets.{Block, Paragraph, Tabs, Textarea}
    alias Lemieux.TUI
    alias Lemieux.TUI.{QuestionFlow, Responsive, Screen, Takeover}
    alias Lemieux.TUI.TaskPanel.View, as: Panel

    @prompts %{
      goal:
        {"What should the team accomplish?",
         "Describe the outcome, the problem and where to start."},
      success: {"What will prove it is done?", "Leave blank for the lead to propose checks."},
      constraints:
        {"Scope and limits (optional)", "What must stay unchanged? Include any access limits."},
      steps:
        {"Which proposed steps should the lead consider?",
         "Edit the outline or clear it to let the lead choose the approach."},
      mode: {"Who assigns work?", "Either way, the lead plans and gives the final answer."},
      lead: {"Lead model", "This model drafts the plan and coordinates the work."},
      member: {"New teammates", "Use role defaults, follow the lead or pick one model."}
    }

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), Rect.t()}]
    def render(state, panes) do
      area = area(panes)
      inner = inner(area)
      flow = state.modal

      Takeover.frame(area, title(flow, inner)) ++
        for {_action, widget, rect} <- widgets(state, inner),
            rect.width > 0 and rect.height > 0,
            do: {widget, rect}
    end

    @doc false
    @spec hit(state :: TUI.t(), panes :: map(), event :: map()) :: term()
    def hit(state, panes, event) do
      inner = panes |> area() |> inner()

      Enum.find_value(widgets(state, inner), fn {action, _, rect} ->
        if Takeover.inside?(event, rect), do: target(action, rect, event)
      end)
    end

    defp target(:editor, rect, event), do: {:editor, rect, event.x - rect.x, event.y - rect.y}
    defp target(action, _, _), do: action

    @doc false
    @spec can_submit?(panes :: map()) :: boolean()
    def can_submit?(panes), do: enough_space?(inner(area(panes)))

    defp enough_space?(rect), do: rect.width >= 31 and rect.height >= 6
    defp area(panes), do: Takeover.area(panes, 15)

    defp inner(area) do
      rect = Takeover.tray_inner(area)
      if rect.width >= 40, do: %{rect | x: rect.x + 1, width: rect.width - 2}, else: rect
    end

    # Repurpose the title on compact screens so all six answers, the
    # planning notice and its confirmation fit on a 38 × 12 terminal.
    defp title(%{review?: true}, %{width: width}) when width < 57,
      do: " New session · prior chat saved. "

    defp title(flow, _inner) do
      mode = get_in(flow.answers, [:mode, "selected", Access.at(0)]) || flow.defaults.mode
      step = if flow.review?, do: "Review ↑↓", else: QuestionFlow.current(flow).text
      " #{String.capitalize(mode)} · #{flow.index + 1}/#{length(flow.questions) + 1} #{step} "
    end

    defp widgets(state, inner) do
      flow = state.modal
      accent = %Style{fg: Screen.accent(state), modifiers: [:bold]}

      if enough_space?(inner) do
        tabs? = inner.width >= 61 and inner.height >= 10
        offset = if tabs?, do: min(inner.height - 9, 2), else: 0
        height = inner.height - offset - if(flow.notice, do: 2, else: 1)
        body = Takeover.rows(inner, offset, height)

        tabs(flow, inner, tabs?, accent) ++
          fields(flow, body, accent) ++
          footer(flow, inner, accent)
      else
        [row("Enlarge window · Esc cancels", inner, 0)]
      end
    end

    defp tabs(_flow, _inner, false, _accent), do: []

    defp tabs(flow, inner, true, accent) do
      tabs = %Tabs{
        titles: Enum.map(flow.questions, & &1.text) ++ ["Review"],
        selected: flow.index,
        highlight_style: accent,
        divider: "│"
      }

      [{nil, tabs, Takeover.rows(inner, 0, 1)}]
    end

    defp fields(%{review?: true} = flow, body, accent) do
      notice =
        if body.width >= 57 do
          [
            "Lead drafts a read-only plan in a new session.",
            "Previous chat saved. Review before members start."
          ]
        else
          ["Lead drafts a read-only plan.", "Review before members start."]
        end

      count = body.height - length(notice)
      first = min(flow.review_index, max(length(flow.questions) - count, 0))

      answers =
        flow.questions
        |> Enum.slice(first, count)
        |> Enum.with_index(first)
        |> Enum.map(fn {question, index} ->
          selected = flow.review_index == index
          label = "#{question.text} · #{answer(question.id, flow.answers[question.id])}"
          label = with_effort(label, flow.efforts[question.id], body.width - 2)
          option(label, selected, body, index - first, {:review, index}, accent)
        end)

      answers ++ Enum.map(Enum.with_index(notice, count), fn {text, i} -> row(text, body, i) end)
    end

    defp fields(flow, body, accent) do
      id = QuestionFlow.current(flow).id
      {prompt, hint} = @prompts[id]

      hint =
        if id == :mode and Map.has_key?(flow.inputs, :steps),
          do: "Filled from your plan · Shift+Tab to edit the brief or steps.",
          else: hint

      extra = if body.height >= 7 and body.width >= 55, do: [row(hint, body, 1)], else: []
      offset = length(extra) + 1
      space = Takeover.rows(body, offset, body.height - offset)
      [row(prompt, body, 0, nil, accent)] ++ extra ++ field(flow, id, space, accent)
    end

    defp field(%{other?: true} = flow, id, space, _accent) do
      editor = %Textarea{
        state: flow.inputs[id],
        wrap_mode: :word_or_glyph,
        cursor_style: %Style{modifiers: [:reversed]}
      }

      label = if id == :goal, do: " Goal ", else: " Optional "
      frame = %Block{title: label, borders: [:all], border_type: :rounded}
      [{nil, frame, space}, {:editor, editor, Takeover.tray_inner(space)}]
    end

    defp field(flow, id, space, accent) do
      controls = controls(flow, id, space, accent)
      offset = if controls == [], do: 0, else: 2
      count = space.height - offset
      first = max(flow.selected - count + 1, 0)
      options = QuestionFlow.current(flow).options

      rows =
        options
        |> Enum.slice(first, count)
        |> Enum.with_index(first)
        |> Enum.map(fn {item, index} ->
          option(
            label(item, space.width),
            flow.selected == index,
            space,
            offset + index - first,
            {:option, index},
            accent
          )
        end)

      controls ++ if(rows == [], do: [row("No matching models", space, offset)], else: rows)
    end

    defp controls(_flow, :mode, _space, _accent), do: []

    defp controls(flow, id, space, accent) do
      search = row("Search · #{flow.query}▏", space, 0)
      [search | effort_row(flow.efforts[id], space, accent)]
    end

    defp effort_row(%{levels: [_ | _], value: value}, space, accent) do
      right = %{space | x: space.x + 4, width: 3}
      label = %{space | x: space.x + 8, width: space.width - 8}

      [
        row("[←]", %{space | width: 3}, 1, {:effort, -1}, accent),
        row("[→]", right, 1, {:effort, 1}, accent),
        row("Effort · #{value || "default"}", label, 1, nil, accent)
      ]
    end

    defp effort_row(%{choice: "auto"}, space, _accent),
      do: [row("Effort · role defaults", space, 1)]

    defp effort_row(%{levels: []}, space, _accent),
      do: [row("Effort · no levels offered", space, 1)]

    defp effort_row(nil, _, _), do: []

    defp with_effort(label, %{value: level}, width) when is_binary(level) do
      Responsive.fit(label, width - String.length(level) - 3) <> " · " <> level
    end

    defp with_effort(label, _, _), do: label

    defp label(%{id: "auto"}, width) when width < 50, do: "auto · role profile or lead"
    defp label(%{id: "lead"}, width) when width < 50, do: "lead · same model as lead"
    defp label(item, _width), do: item.label

    defp answer(:mode, %{"selected" => [mode]}),
      do: String.capitalize(mode)

    defp answer(_, %{"selected" => [value]}), do: value
    defp answer(:success, %{"text" => ""}), do: "Lead proposes checks"
    defp answer(_, %{"text" => ""}), do: "None"
    defp answer(_, %{"text" => value}), do: String.replace(value, ~r/\s+/u, " ")

    defp option(label, true, space, i, target, accent),
      do: row("› " <> label, space, i, target, accent)

    defp option(label, false, space, i, target, _accent), do: row("  " <> label, space, i, target)

    defp footer(flow, inner, accent) do
      bottom = inner.height - 1
      notice = if flow.notice, do: [row(flow.notice, inner, bottom - 1, nil, accent)], else: []
      buttons = buttons(flow)
      placed = Panel.place_buttons(buttons, inner, bottom)

      labels = for {action, text, rect} <- placed, do: row(text, rect, 0, action, accent)
      {_, _, last} = List.last(placed)
      x = last.x + last.width + 2
      hint = %{inner | x: x, width: max(inner.x + inner.width - x, 0)}

      notice ++ labels ++ [row(hint(flow, hint.width), hint, bottom)]
    end

    defp buttons(%{review?: true} = flow) do
      last = length(flow.questions)
      marker = if flow.review_index == last, do: "› ", else: ""

      [
        {:back, "[Back]"},
        {:cancel, "[Cancel]"},
        {:draft, marker <> "[Draft plan]"}
      ]
    end

    defp buttons(%{index: 0}), do: [{:next, "[Next]"}, {:cancel, "[Cancel]"}]

    defp buttons(flow) do
      next = if flow.index == length(flow.questions) - 1, do: "[Review]", else: "[Next]"
      [{:next, next}, {:back, "[Back]"}, {:cancel, "[Cancel]"}]
    end

    defp hint(%{other?: true}, width) when width < 10, do: "↵"
    defp hint(%{other?: true}, width) when width < 45, do: "Enter next"
    defp hint(%{other?: true}, _), do: "Enter next · Shift+Enter newline · Esc cancel"
    defp hint(_, width) when width < 12, do: "↑↓"
    defp hint(_, width) when width < 35, do: "↑↓ · Enter"
    defp hint(%{review?: true}, _), do: "↑↓ Edit · Enter choose · Esc cancel"
    defp hint(_, _), do: "↑↓ Choose · Enter next · Esc cancel"

    defp row(text, space, i, action \\ nil, style \\ %Style{}) do
      widget = %Paragraph{text: Responsive.fit(text, space.width), style: style}
      {action, widget, Takeover.rows(space, i, 1)}
    end
  end
end
