if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.FeedbackWizard.View do
    @moduledoc false

    alias ExRatatui.Style
    alias ExRatatui.Widgets.{Paragraph, Textarea}
    alias Lemieux.TUI
    alias Lemieux.TUI.FeedbackWizard.Fields
    alias Lemieux.TUI.{Responsive, Takeover, Width, Wizard, WizardStyle}
    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.Wizard.{Input, View}

    @doc "Place the current question, saved answers or review and the available actions."
    @spec build(state :: TUI.t(), panes :: map()) :: map()
    def build(%{modal: m} = state, panes) do
      area = Takeover.area(panes, height(m, panes.input.width))
      inner = Takeover.tray_inner(area)
      look = WizardStyle.for_state(state)

      base = %{
        area: area,
        inner: inner,
        look: look,
        title: "Feedback",
        items: [],
        offset: 0,
        last: 0,
        more?: false,
        page: 1,
        visible?: inner.height >= 7 and inner.width >= 25
      }

      case m.phase do
        :loading -> message(base, "Reading recent events…  Esc cancel")
        :saving -> message(base, "Saving local feedback…")
        :editing when base.visible? -> form(base, m, Input.submit_label(state))
        :editing -> message(base, "Enlarge · Esc cancel")
      end
    end

    defp height(%{phase: :editing, review?: true} = form, width) do
      note = get_in(form.answers, [:text, "text"]) || ""
      lines = String.split(note, "\n")
      extra = length(lines) - 1 + div(Width.of(note), max(width - 14, 1))
      min(21, 12 + extra)
    end

    defp height(%{phase: :editing, other?: true}, _), do: 12

    defp height(%{phase: :editing} = form, _),
      do: min(16, max(12, 9 + length(Wizard.current(form).options)))

    defp height(_, _), do: 5

    defp message(view, text),
      do: %{view | items: [{nil, %Paragraph{text: text, style: view.look.activity}, view.inner}]}

    defp form(%{inner: inner, look: look} = view, form, key) do
      labels = Enum.map(form.questions, & &1.text)
      title = if form.review?, do: "Review", else: Wizard.current(form).text
      title = "Feedback · #{form.index + 1}/#{length(labels) + 1} #{title}"

      tabs =
        if inner.width >= 65 and inner.height >= 10,
          do: [{nil, WizardStyle.tabs(form, labels, look), Takeover.rows(inner, 0, 1)}],
          else: []

      # Reserve footer space using the longest primary action. Editing or
      # scrolling the review must not change the height of the page.
      actions = controls(form, key, false)
      bottom = inner.height - View.button_height(actions, inner.width)
      top = length(tabs)
      body = Takeover.rows(inner, top, max(bottom - top - 1, 0))
      {view, content} = body(view, form, body)
      status = form.notice || hint(form, view)

      note =
        {nil,
         %Paragraph{
           text: Responsive.fit(status, inner.width),
           style: if(form.notice, do: look.warning, else: look.hint)
         }, Takeover.rows(inner, bottom - 1, 1)}

      buttons = buttons(controls(form, key, view.more?), inner, bottom, look)
      %{view | title: title, items: tabs ++ content ++ [note | buttons]}
    end

    defp body(view, %{review?: true} = form, area), do: review(view, form, area)

    defp body(view, form, area) do
      q = Wizard.current(form)
      header = prompt(view.look, form, q, area)
      space = Takeover.rows(area, length(header), max(0, area.height - length(header)))
      {view, content} = field(view, form, q, space)
      {view, header ++ content}
    end

    defp prompt(look, form, q, area) do
      title =
        {nil, %Paragraph{text: Responsive.fit(q.title, area.width), style: look.prompt},
         Takeover.rows(area, 0, 1)}

      if q.id in [:type, :scope, :durability] and area.height >= 3 do
        anchor = Fields.value(form, Enum.find(form.questions, &(&1.id == :anchor)))
        cited = WizardStyle.field("Citing  ", anchor, area.width, look.activity, look.text)
        [title, {nil, cited, Takeover.rows(area, 1, 1)}]
      else
        [title]
      end
    end

    defp field(view, %{other?: true} = form, _, area) do
      editor = %Textarea{
        state: form.editor,
        wrap_mode: :word_or_glyph,
        cursor_style: %Style{modifiers: [:reversed]}
      }

      if area.height < 3 do
        {view, [{:editor, editor, area}]}
      else
        frame = WizardStyle.block(" Feedback note ", view.look)
        {view, [{nil, frame, area}, {:editor, editor, Takeover.tray_inner(area)}]}
      end
    end

    defp field(view, form, q, area) do
      selected = Enum.at(q.options, form.selected)
      detail = selected.description || excerpt(selected, area.width, form)
      lines = Wrap.wrap([{detail, view.look.answer}], area.width)
      extra = min(length(lines), max(area.height - 2, 0))
      rows = max(area.height - extra, 1)

      choices =
        for {option, index} <- View.visible(q.options, form.selected, rows) do
          item = %{option | description: if(option.default?, do: "default")}

          {{:choice, index},
           WizardStyle.choice(item, form.selected == index, area.width, view.look)}
        end

      placed =
        Enum.with_index(choices, fn {action, widget}, row ->
          {action, widget, Takeover.rows(area, row, 1)}
        end)

      description = {nil, %Paragraph{text: lines}, Takeover.rows(area, rows, extra)}
      {%{view | page: rows}, placed ++ [description]}
    end

    defp excerpt(item, width, form) do
      if Width.of(item.label) + if(item.default?, do: 12, else: 2) > width,
        do: item.label,
        else: "Event #{item.id} of #{length(form.anchors)} · newest first"
    end

    defp review(view, form, area) do
      rows = review_rows(form, area, view.look)
      last = max(length(rows) - area.height, 0)
      first = min(last, form.body_scroll)
      saving? = form.review_index == length(form.questions)
      offset = if saving?, do: first, else: edit_offset(rows, form.review_index, first, last)

      items =
        rows
        |> Enum.slice(offset, area.height)
        |> Enum.with_index(fn {index, line}, pos ->
          {{:edit, index}, %Paragraph{text: [line]}, Takeover.rows(area, pos, 1)}
        end)

      {%{view | offset: offset, last: last, page: area.height, more?: saving? and offset < last},
       items}
    end

    defp edit_offset(rows, index, default, last),
      do: min(Enum.find_index(rows, &(elem(&1, 0) == index)) || default, last)

    defp review_rows(form, area, look) do
      form.questions
      |> Enum.with_index()
      |> Enum.flat_map(fn {question, index} ->
        active? = form.review_index == index
        {marker, style} = WizardStyle.selection(active?, look)
        style = if active?, do: style, else: look.prompt
        label = marker <> String.pad_trailing(question.text, 10)
        text = Fields.value(form, question)

        Wrap.field({label, style}, {text, look.text}, area.width)
        |> Enum.map(&{index, &1})
      end)
    end

    defp controls(form, key, more?) do
      primary =
        cond do
          more? -> "[#{key} More]"
          form.review? and form.review_index < length(form.questions) -> "[#{key} Edit]"
          form.review? -> "[#{key} Save]"
          form.editing? -> "[#{key} Review]"
          true -> "[#{key} Next]"
        end

      back = if form.index == 0 and not form.editing?, do: [], else: [back_tab: "[Back]"]
      [enter: primary] ++ back ++ [cancel: "[Esc Cancel]"]
    end

    defp hint(_, %{more?: true}), do: "PgDn · read more before saving"
    defp hint(%{review?: true}, _), do: "↑↓ edit · local record only"
    defp hint(%{other?: true}, _), do: "Shift-Enter newline · local record only"
    defp hint(%{query: ""}, _), do: "↑↓ select · type a choice · Shift-Tab back"
    defp hint(form, _), do: "Choice · " <> form.query

    defp buttons(actions, inner, start, look) do
      for {action, label, rect} <- View.place_buttons(actions, inner, start) do
        style = if action == :enter, do: look.primary, else: look.hint
        {action, %Paragraph{text: label, style: style}, rect}
      end
    end

    @doc "Draw feedback controls with the editor and review at the measured offsets."
    @spec render(view :: map()) :: list()
    def render(view), do: View.render(view.area, " #{view.title} ", view.look, view.items)

    @doc "Resolve a feedback action or a cursor position in the note editor."
    @spec hit(view :: map(), event :: map()) :: term()
    def hit(view, event), do: View.hit(view.items, event)
  end
end
