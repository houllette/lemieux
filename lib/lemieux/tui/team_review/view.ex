if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TeamReview.View do
    @moduledoc false

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Widgets.{Paragraph, Textarea}
    alias Lemieux.CLI.Sanitize
    alias Lemieux.TUI
    alias Lemieux.TUI.{Responsive, Screen, Takeover, Window, WizardStyle}
    alias Lemieux.TUI.Wizard.View, as: Controls

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), Rect.t()}]
    def render(state, panes) do
      area = area(panes)
      title = " Review team plan · r#{state.modal.review.revision} "
      look = WizardStyle.for_state(state)
      items = widgets(state, panes, look)

      Controls.render(area, title, look, items)
    end

    @doc false
    @spec hit(state :: TUI.t(), event :: map()) :: term()
    def hit(state, event) do
      look = WizardStyle.for_state(state)

      Controls.hit(widgets(state, Screen.panes(state), look), event)
    end

    @doc false
    @spec usable?(panes :: map()) :: boolean()
    def usable?(panes) do
      inner = Takeover.tray_inner(area(panes))
      inner.width >= 31 and inner.height >= 5
    end

    defp area(panes), do: Takeover.area(panes, panes.input.y + panes.input.height)
    defp inner(state), do: state |> Screen.panes() |> area() |> Takeover.tray_inner()

    @doc false
    @spec page(state :: TUI.t()) :: pos_integer()
    def page(state), do: max(inner(state).height - 3, 1)

    @doc false
    @spec last(state :: TUI.t()) :: non_neg_integer()
    def last(state) do
      inner = inner(state)
      max(length(lines(state, inner.width)) - max(inner.height - 2, 1), 0)
    end

    defp widgets(state, panes, look) do
      inner = Takeover.tray_inner(area(panes))

      if usable?(panes) do
        body = Takeover.rows(inner, 0, inner.height - 2)
        {content, hint} = content(state, body, look)
        status = Sanitize.visible(state.modal.notice || hint)
        status_row = row(status, inner, body.height, status_style(state.modal, look))
        buttons = buttons(state.modal, inner.width)

        controls =
          for {action, label, rect} <- Controls.place_buttons(buttons, inner, inner.height - 1),
              do: {action, %Paragraph{text: label, style: button_style(action, look)}, rect}

        content ++ [status_row | controls]
      else
        [row("Enlarge to review · Esc back", inner, 0, look.warning)]
      end
    end

    defp status_style(%{notice: notice}, look) when is_binary(notice), do: look.error
    defp status_style(%{stage: :confirm}, look), do: look.warning
    defp status_style(%{stage: :saving}, look), do: look.activity
    defp status_style(%{review: %{summary: ""}, stage: :review}, look), do: look.warning
    defp status_style(_, look), do: look.hint

    defp button_style(:close, look), do: look.hint
    defp button_style(:revise, look), do: look.focus
    defp button_style(_, look), do: look.primary

    defp content(%{modal: %{stage: :revise} = modal}, body, look) do
      text = %Textarea{
        state: modal.editor,
        wrap_mode: :word_or_glyph,
        cursor_style: %Style{modifiers: [:reversed]}
      }

      title = row("What should the lead change?", body, 0, look.prompt)
      editor = {:editor, text, Takeover.rows(body, 1, body.height - 1)}
      {[title, editor], "Lead revises the plan only · Shift+Enter newline"}
    end

    defp content(state, body, look) do
      lines = lines(state, body.width)
      count = length(lines)
      offset = min(state.modal.offset, max(count - body.height, 0))

      content =
        lines
        |> Enum.slice(offset, body.height)
        |> Enum.with_index()
        |> Enum.map(fn {{role, text}, n} ->
          row(text, body, n, Map.fetch!(look, role))
        end)

      range = "#{offset + 1}–#{min(count, offset + body.height)}/#{count}"
      hint = hint(state.modal, if(count > body.height, do: "↑↓ #{range} · ", else: ""))
      {content, hint}
    end

    defp hint(%{stage: :saving}, _), do: "Saving your decision…"

    defp hint(%{stage: :confirm}, _),
      do: "Start work under current permissions? Teammates use additional tokens."

    defp hint(%{review: %{summary: ""}}, _),
      do: "No fresh plan · request changes or return to chat"

    defp hint(_, scroll), do: scroll <> "Read-only until you approve · F5 reopens this plan"

    defp buttons(%{stage: :saving}, _), do: []
    defp buttons(%{stage: :revise}, _), do: [submit: "[Enter Send]", close: "[Esc Back]"]

    defp buttons(%{stage: :confirm}, width) when width < 33,
      do: [submit: "[Enter Run]", close: "[Esc Back]"]

    defp buttons(%{stage: :confirm}, _),
      do: [submit: "[Enter Approve & run]", close: "[Esc Back]"]

    defp buttons(%{review: %{summary: summary}}, width) do
      primary = if summary == "", do: [], else: [approve: "[a Approve…]"]

      if width >= 50,
        do: primary ++ [revise: "[r Request changes]", close: "[Esc Read chat]"],
        else: primary ++ [revise: "[r Revise]", close: "[Esc]"]
    end

    defp lines(state, width) do
      %{summary: summary, spec: spec} = state.modal.review
      member = get_in(state.session_view, [:team_models, :member]) || spec.member
      lead = state.conversation.model || spec.lead

      member_effort = member_effort(state, member, lead, spec)

      [
        warning:
          if(state.modal.review[:interrupted?],
            do: "Planning interrupted · check the draft or request changes"
          ),
        prompt: "Goal · #{String.capitalize(spec.mode)}",
        text: spec.goal,
        prompt: "Done when",
        text: success(spec.success),
        prompt: if(spec.constraints != "", do: "Scope and limits"),
        text: if(spec.constraints != "", do: spec.constraints),
        prompt: if(spec[:steps] not in [nil, ""], do: "Original outline"),
        text: spec[:steps],
        activity:
          "Lead · #{model(lead, state.conversation.reasoning_effort)}   Members · #{model(member, member_effort)}",
        warning: changed("Lead", spec.lead, lead),
        warning: changed("Member", spec.member, member),
        warning: changed_effort("Lead", spec[:lead_effort], state.conversation.reasoning_effort),
        warning: changed_effort("Member", spec[:member_effort], member_effort),
        prompt: "Proposed assignments",
        text: assignments(summary),
        prompt: if(state.modal.review[:note], do: "Lead's notes"),
        text: state.modal.review[:note]
      ]
      |> Enum.reject(fn {_, text} -> is_nil(text) end)
      |> Enum.flat_map(&wrapped(&1, max(width, 2)))
    end

    defp member_effort(_state, "lead", lead, spec) when lead != spec.lead, do: nil

    defp member_effort(state, _, _, _),
      do: get_in(state.session_view, [:team_models, :member_effort])

    defp model(name, level) when level in [nil, "default"], do: name
    defp model(name, level), do: "#{name} · #{level}"

    defp changed_effort(_role, nil, _current), do: nil
    defp changed_effort(_role, level, level), do: nil

    defp changed_effort(role, previous, current),
      do: "#{role} effort changed from #{previous} to #{current || "role defaults"}."

    defp success(""), do: "Check the lead's proposed verification steps."
    defp success(criteria), do: criteria

    defp changed(_role, model, model), do: nil

    defp changed(role, previous, _),
      do: "#{role} choice changed from #{previous}. Esc then F6 to adjust."

    defp assignments(""),
      do:
        "The lead has not saved a new set of tasks. Ask for a concrete plan with verification steps."

    defp assignments(summary), do: summary

    # Model-generated titles are data. Keep control characters visible and
    # never interpret them as terminal codes, links or keyboard shortcuts.
    defp wrapped({role, text}, width) do
      for line <- String.split(text, "\n"),
          row <- Window.wrap(Sanitize.visible(line), width),
          do: {role, row}
    end

    defp row(text, body, i, style) do
      {nil, %Paragraph{text: Responsive.fit(text, body.width), style: style},
       Takeover.rows(body, i, 1)}
    end
  end
end
