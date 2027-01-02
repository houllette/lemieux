if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TeamSetup.View do
    @moduledoc """
    A question panel with a searchable catalog and an explicit planning action.
    Only visible model rows are drawn. Mouse targets use the same rectangles.
    """

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Widgets.{Paragraph, Textarea}
    alias Lemieux.TUI
    alias Lemieux.TUI.{ModelPicker, Responsive, Takeover, Width, Wizard, WizardStyle}
    alias Lemieux.TUI.Wizard.View, as: Controls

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
      look = WizardStyle.for_state(state)

      flow = Map.put(state.modal, :submit_key, Wizard.Input.submit_label(state))
      Controls.render(area, title(flow, inner), look, widgets(flow, inner, look))
    end

    @doc false
    @spec hit(state :: TUI.t(), panes :: map(), event :: map()) :: term()
    def hit(state, panes, event) do
      inner = panes |> area() |> inner()

      look = WizardStyle.for_state(state)

      Controls.hit(widgets(state.modal, inner, look), event)
    end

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
      step = if flow.review?, do: "Review ↑↓", else: Wizard.current(flow).text
      " #{String.capitalize(mode)} · #{flow.index + 1}/#{length(flow.questions) + 1} #{step} "
    end

    @doc "Number of selectable rows visible below the prompt and search controls."
    @spec page_size(flow :: map(), panes :: map()) :: pos_integer()
    def page_size(flow, panes) do
      {_, body} = body(flow, inner(area(panes)))
      controls = if Wizard.current(flow).id == :mode, do: 0, else: 2
      max(field_space(body).height - controls, 1)
    end

    defp body(flow, inner) do
      tabs? = inner.width >= 61 and inner.height >= 10
      offset = if tabs?, do: min(inner.height - 9, 2), else: 0
      height = inner.height - offset - if(flow.notice, do: 2, else: 1)
      {tabs?, Takeover.rows(inner, offset, max(height, 0))}
    end

    defp field_space(body) do
      offset = if body.height >= 7 and body.width >= 55, do: 2, else: 1
      Takeover.rows(body, offset, max(body.height - offset, 0))
    end

    defp widgets(flow, inner, look) do
      if enough_space?(inner) do
        {tabs?, body} = body(flow, inner)

        tabs(flow, inner, tabs?, look) ++
          fields(flow, body, look) ++
          footer(flow, inner, look)
      else
        [row("Enlarge window · Esc cancels", inner, 0, nil, look.warning)]
      end
    end

    defp tabs(_flow, _inner, false, _look), do: []

    defp tabs(flow, inner, true, look) do
      tabs = WizardStyle.tabs(flow, Enum.map(flow.questions, & &1.text), look)
      [{nil, tabs, Takeover.rows(inner, 0, 1)}]
    end

    defp fields(%{review?: true} = flow, body, look) do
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
          {marker, style} =
            if flow.review_index == index, do: {"› ", look.focus}, else: {"  ", look.prompt}

          label = "#{marker}#{question.text} · "
          saved = flow.answers[question.id]
          value = answer(question.id, saved)
          room = body.width - Width.of(label)
          value = with_effort(value, flow.efforts[question.id], room)
          colour = if saved == %{"text" => ""}, do: look.hint, else: look.answer
          widget = WizardStyle.field(label, value, body.width, style, colour)
          {{:review, index}, widget, Takeover.rows(body, index - first, 1)}
        end)

      answers ++
        Enum.map(Enum.with_index(notice, count), fn {text, i} ->
          row(text, body, i, nil, look.hint)
        end)
    end

    defp fields(flow, body, look) do
      id = Wizard.current(flow).id
      {prompt, hint} = @prompts[id]

      hint =
        if id == :mode and Map.has_key?(flow.inputs, :steps),
          do: "Filled from your plan · Shift+Tab to edit the brief or steps.",
          else: hint

      space = field_space(body)

      extra =
        if space.y == body.y + 2,
          do: [row(hint, body, 1, nil, look.hint)],
          else: []

      [row(prompt, body, 0, nil, look.prompt)] ++ extra ++ field(flow, id, space, look)
    end

    defp field(%{other?: true} = flow, id, space, look) do
      editor = %Textarea{
        state: flow.inputs[id],
        wrap_mode: :word_or_glyph,
        cursor_style: %Style{modifiers: [:reversed]}
      }

      label = if id == :goal, do: " Goal ", else: " Optional "
      frame = WizardStyle.block(label, look)
      [{nil, frame, space}, {:editor, editor, Takeover.tray_inner(space)}]
    end

    defp field(flow, id, space, look) do
      controls = controls(flow, id, space, look)
      offset = if controls == [], do: 0, else: 2
      list = Takeover.rows(space, offset, max(space.height - offset, 0))
      controls ++ ModelPicker.rows(Wizard.current(flow).options, flow.selected, list, look)
    end

    defp controls(_flow, :mode, _space, _look), do: []

    defp controls(flow, id, space, look) do
      search =
        ModelPicker.search(flow.query, space.width, look)

      [{nil, search, Takeover.rows(space, 0, 1)} | effort_row(flow.efforts[id], space, look)]
    end

    defp effort_row(%{levels: [_ | _], value: value}, space, look) do
      right = %{space | x: space.x + 4, width: 3}
      label = %{space | x: space.x + 8, width: space.width - 8}

      effort =
        WizardStyle.field("Effort · ", value || "default", label.width, look.prompt, look.answer)

      [
        row("[←]", %{space | width: 3}, 1, {:effort, -1}, look.focus),
        row("[→]", right, 1, {:effort, 1}, look.focus),
        {nil, effort, Takeover.rows(label, 1, 1)}
      ]
    end

    defp effort_row(%{choice: "auto"}, space, look),
      do: [row("Effort · role defaults", space, 1, nil, look.hint)]

    defp effort_row(%{levels: []}, space, look),
      do: [row("Effort · no levels offered", space, 1, nil, look.hint)]

    defp effort_row(nil, _, _), do: []

    defp with_effort(label, %{value: level}, width) when is_binary(level) do
      Responsive.fit(label, width - String.length(level) - 3) <> " · " <> level
    end

    defp with_effort(label, _, _), do: label

    defp answer(:mode, %{"selected" => [mode]}),
      do: String.capitalize(mode)

    defp answer(_, %{"selected" => [value]}), do: value
    defp answer(:success, %{"text" => ""}), do: "Lead proposes checks"
    defp answer(_, %{"text" => ""}), do: "None"
    defp answer(_, %{"text" => value}), do: String.replace(value, ~r/\s+/u, " ")

    defp button_style(:next, _, look), do: look.primary

    defp button_style(:draft, flow, look) do
      if flow.review_index == length(flow.questions), do: look.focus, else: look.primary
    end

    defp button_style(:back, _, look), do: look.text
    defp button_style(:cancel, _, look), do: look.hint

    defp footer(flow, inner, look) do
      bottom = inner.height - 1
      style = if flow[:launching], do: look.activity, else: look.error
      notice = if flow.notice, do: [row(flow.notice, inner, bottom - 1, nil, style)], else: []
      buttons = buttons(flow)
      placed = Controls.place_buttons(buttons, inner, bottom)

      labels =
        for {action, text, rect} <- placed,
            do: row(text, rect, 0, action, button_style(action, flow, look))

      {_, _, last} = List.last(placed)
      x = last.x + last.width + 2
      hint = %{inner | x: x, width: max(inner.x + inner.width - x, 0)}

      key = Map.get(flow, :submit_key, "Enter")
      notice ++ labels ++ [row(hint(flow, hint.width, key), hint, bottom, nil, look.hint)]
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

    defp hint(%{other?: true}, width, key) when width < 10, do: key
    defp hint(%{other?: true}, width, key) when width < 45, do: "#{key} next"
    defp hint(%{other?: true}, _, key), do: "#{key} next · Shift+Enter newline · Esc cancel"
    defp hint(_, width, _) when width < 12, do: "↑↓"
    defp hint(_, width, key) when width < 35, do: "↑↓ · #{key}"
    defp hint(%{review?: true}, _, key), do: "↑↓ Edit · #{key} choose · Esc cancel"
    defp hint(_, _, key), do: "↑↓ Choose · #{key} next · Esc cancel"

    defp row(text, space, i, action, style) do
      widget = %Paragraph{text: Responsive.fit(text, space.width), style: style}
      {action, widget, Takeover.rows(space, i, 1)}
    end
  end
end
