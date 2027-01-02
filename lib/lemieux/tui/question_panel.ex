if Code.ensure_loaded?(ExRatatui.Layout.Rect) do
  defmodule Lemieux.TUI.QuestionPanel do
    @moduledoc "Draws the compact, tabbed ask_user panel around its editor."

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Text.Line
    alias ExRatatui.Text.Span
    alias ExRatatui.Widgets.Paragraph
    alias ExRatatui.Widgets.Textarea
    alias Lemieux.TUI.MCPForm
    alias Lemieux.TUI.QuestionFlow
    alias Lemieux.TUI.QuestionSelection
    alias Lemieux.TUI.Responsive
    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.Takeover
    alias Lemieux.TUI.Theme
    alias Lemieux.TUI.Width
    alias Lemieux.TUI.WizardStyle

    @doc """
    Widgets for the question panel over the transcript and input.

    `accent` marks the row being chosen, as it does on every menu on the
    screen. What a person has answered, and the notes they add, take their
    colour from `theme` — its `children.ok`, or `voices.question` where that
    is the accent — so the light palette draws them in colours a pale page
    can show. Without a `theme`, the dark one's.
    """
    @spec render(
            flow :: map(),
            panes :: map(),
            editor :: term(),
            accent :: Theme.colour(),
            theme :: Theme.t(),
            cursor_style :: Style.t()
          ) :: [{term(), Rect.t()}]
    def render(
          flow,
          panes,
          editor,
          accent,
          theme \\ Theme.default(),
          cursor_style \\ %Style{modifiers: [:reversed]}
        ) do
      look = WizardStyle.new(theme, accent)
      area = area(flow, panes)

      if enough_space?(area) do
        render_panel(flow, panes, editor, cursor_style, look)
      else
        Takeover.frame(area, WizardStyle.block(title(flow), look)) ++
          [
            {%Paragraph{text: "Enlarge window · Esc back", style: look.warning},
             Takeover.tray_inner(area)}
          ]
      end
    end

    @doc "Only activate a review action that is actually visible after scrolling or resizing."
    @spec usable?(flow :: map(), panes :: map()) :: boolean()
    def usable?(flow, panes) do
      enough_space?(area(flow, panes)) and (not flow.review? or visible_review?(flow, panes))
    end

    defp visible_review?(flow, panes) do
      body = selection_views(flow, panes).body

      index = selected_line(body.rows)

      index >= body.scroll and index < body.scroll + body.area.height
    end

    defp enough_space?(area), do: area.height >= 11 and area.width >= 24

    @doc "The editable interior of the footer. A clipped or read-only footer has no target."
    @spec editor_area(flow :: map(), panes :: map()) :: Rect.t() | nil
    def editor_area(flow, panes) do
      area = area(flow, panes)

      if enough_space?(area) and (flow.other? or not is_nil(flow.note_option)),
        do: Takeover.tray_inner(input_area(area))
    end

    defp input_area(area),
      do: %Rect{x: area.x + 2, y: area.y + area.height - 4, width: area.width - 4, height: 3}

    defp render_panel(flow, panes, editor, cursor_style, look) do
      bottom = panes.input.y + panes.input.height
      inner_width = max(panes.input.width - 4, 1)
      views = selection_views(flow, panes, look)
      lines = QuestionSelection.highlight(flow, views.body)
      area = views.body.panel
      body = views.body.area
      tab_area = %Rect{x: area.x + 2, y: area.y + 1, width: inner_width, height: 1}

      input_area = input_area(area)

      tabs = WizardStyle.tabs(flow, tab_labels(flow), look)

      base =
        Takeover.frame(area, WizardStyle.block(title(flow), look)) ++
          [
            {tabs, tab_area},
            {%Paragraph{text: lines, scroll: {views.body.scroll, 0}}, body},
            {footer(flow, editor, cursor_style, look), input_area}
          ] ++ status(flow, %{input_area | y: bottom - 5, height: 1}, look)

      if views.visual do
        side = %Rect{
          x: body.x + body.width + 2,
          y: body.y,
          width: inner_width - body.width - 2,
          height: body.height
        }

        base ++
          [
            {%Paragraph{
               text: QuestionSelection.highlight(flow, views.visual),
               scroll: {views.visual.scroll, 0},
               block: WizardStyle.block(views.visual.title, look)
             }, side}
          ]
      else
        base
      end
    end

    @doc false
    @spec selection_views(flow :: map(), panes :: map(), look :: map()) :: map()
    def selection_views(flow, panes, look \\ WizardStyle.new(Theme.default(), nil)) do
      {inner_width, width, side?} = columns(flow, panes)
      area = area(flow, panes, width, side?)

      body_area = %Rect{
        x: area.x + 2,
        y: area.y + 3,
        width: width,
        height: max(area.height - 8, 1)
      }

      visual = visual(flow)
      sections = body_sections(flow, look, width, if(side?, do: nil, else: visual))
      rows = Enum.flat_map(sections, &elem(&1, 0))

      body = %{
        region: :body,
        panel: area,
        area: body_area,
        rows: rows,
        meta: Enum.flat_map(sections, &section_meta/1),
        scroll: body_scroll(flow, rows, body_area.height),
        signature: {width, side?, flow.index, flow.review?, flow.selected}
      }

      side =
        if side? and visual do
          visual_area = %Rect{
            x: body_area.x + width + 3,
            y: body_area.y + 1,
            width: max(inner_width - width - 4, 1),
            height: max(body_area.height - 2, 1)
          }

          meta = Enum.flat_map(visual.lines, &glyph_rows(plain(&1), visual_area.width))

          %{
            region: :visual,
            title: visual.title,
            area: visual_area,
            rows: Enum.map(meta, &line(&1.text)),
            meta: meta,
            scroll:
              min(Map.get(flow, :visual_scroll, 0), max(length(meta) - visual_area.height, 0)),
            signature: {visual_area.width, flow.index, flow.review?, flow.selected}
          }
        end

      %{body: body, visual: side}
    end

    # Keep each group's copy information beside its rendered lines. Scrolling
    # only needs the lines, so it skips the work of reconstructing soft joins.
    defp section_meta({rows, {:option, option}}),
      do: option_meta(option, Enum.map(rows, &plain/1))

    defp section_meta({rows, :plain}), do: default_meta(rows)
    defp section_meta({_rows, glyphs}), do: glyphs

    defp option_meta(option, raw) do
      prefix =
        String.length(hd(raw)) -
          String.length(
            hd(raw)
            |> String.replace(~r/^[› ] (?:\[[^]]*\]|✓| ) /u, "")
            |> String.trim_leading()
          )

      source =
        (option.label <> if(option.description, do: " — #{option.description}", else: ""))
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()

      {parts, _remaining} =
        raw
        |> Enum.with_index()
        |> Enum.map_reduce(source, fn {text, row}, source ->
          content = text |> String.slice(prefix..-1//1) |> String.trim_leading()

          remaining =
            source |> String.trim_leading() |> String.slice(String.length(content)..-1//1)

          {%{text: text, prefix: prefix, join: source_join(row, source)}, remaining}
        end)

      parts
    end

    defp source_join(0, _source), do: "\n"
    defp source_join(_row, " " <> _rest), do: " "
    defp source_join(_row, _source), do: ""

    defp default_meta(rows),
      do:
        Enum.map(rows, fn row ->
          text = plain(row)
          %{text: text, prefix: if(String.starts_with?(text, "› "), do: 2, else: 0), join: "\n"}
        end)

    defp plain(row), do: Enum.map_join(row.spans, & &1.content)

    @doc false
    @spec copy_text(flow :: map()) :: String.t()
    def copy_text(flow) do
      question = QuestionFlow.current(flow)

      [
        question.text,
        question.diagram
        | Enum.flat_map(question.options, fn option ->
            [option.label, option.description, option.diagram, option.preview]
          end)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")
    end

    @doc "The stationary takeover rect used to reserve transcript viewport space."
    @spec area(flow :: map(), panes :: map()) :: Rect.t()
    def area(flow, panes) do
      {_inner_width, left_width, side?} = columns(flow, panes)
      area(flow, panes, left_width, side?)
    end

    defp columns(flow, panes) do
      inner_width = max(panes.input.width - 4, 1)
      side? = has_visual?(flow) and inner_width >= 58
      left_width = if side?, do: div(inner_width - 2, 2), else: inner_width
      {inner_width, left_width, side?}
    end

    defp area(flow, panes, left_width, side?) do
      body_rows =
        flow.questions
        |> Enum.map(&question_rows(&1, left_width, side?))
        |> Enum.max(fn -> 0 end)
        |> max(4 + 2 * length(flow.questions))

      visual_rows =
        if side?,
          do: flow.questions |> Enum.map(&visual_rows/1) |> Enum.max(fn -> 0 end),
          else: 0

      Takeover.area(panes, max(body_rows, visual_rows) + 8)
    end

    @doc "Scrolls the question body, clamping repeated paging at either end."
    @spec scroll(flow :: map(), panes :: map(), by :: integer()) :: map()
    def scroll(flow, panes, by) do
      {_inner_width, width, side?} = columns(flow, panes)
      look = WizardStyle.new(Theme.default(), nil)
      sections = body_sections(flow, look, width, if(side?, do: nil, else: visual(flow)))
      lines = Enum.flat_map(sections, &elem(&1, 0))
      height = max(area(flow, panes, width, side?).height - 8, 1)
      base = body_scroll(Map.put(flow, :body_scroll, 0), lines, height)
      offset = min(max(body_scroll(flow, lines, height) + by, 0), max(length(lines) - height, 0))
      Map.put(flow, :body_scroll, offset - base)
    end

    defp has_visual?(flow), do: Enum.any?(flow.questions, &(visual_rows(&1) > 0))

    defp visual_rows(question) do
      shared = question.diagram

      question.options
      |> Enum.map(fn option ->
        diagram = option.diagram || shared
        preview = option.preview

        if is_binary(diagram) or is_binary(preview),
          do: length(diagram_lines(diagram)) + length(preview_lines(preview)) + 2,
          else: 0
      end)
      |> Enum.max(fn -> if(is_binary(shared), do: length(diagram_lines(shared)) + 2, else: 0) end)
    end

    defp question_rows(question, width, side?) do
      prompt = length(glyph_rows(question.text, width)) + 1
      inline_diagram = if side?, do: 0, else: max_diagram_rows(question)

      if question.type in ~w(text number) do
        prompt + 1 + inline_diagram
      else
        other = if question.allow_other?, do: 1, else: 0
        extra = 1

        prompt +
          Enum.sum(Enum.map(question.options, &length(wrapped_option(&1, width, "  [ ] ")))) +
          other + extra + inline_diagram
      end
    end

    defp max_diagram_rows(question) do
      question.options
      |> Enum.map(fn option -> length(diagram_lines(option.diagram || question.diagram)) end)
      |> Enum.max(fn -> length(diagram_lines(question.diagram)) end)
    end

    defp footer(flow, editor, cursor, look) when flow.other? or not is_nil(flow.note_option) do
      label = editor_label(flow)
      back = if flow.note_option, do: "Esc returns", else: "Tab questions"
      title = " #{label} · #{submit_key(flow)} saves · #{back} "

      %Textarea{
        state: editor,
        wrap_mode: :word_or_glyph,
        cursor_style: cursor,
        block: WizardStyle.block(title, look)
      }
    end

    defp footer(flow, _editor, _cursor, look),
      do: %Paragraph{
        text: footer_text(flow),
        style: look.hint,
        block: WizardStyle.block(" Answer ", look)
      }

    defp editor_label(%{note_option: :question}), do: "Note for this question"

    defp editor_label(%{note_option: id} = flow) when is_binary(id) do
      option = Enum.find(QuestionFlow.current(flow).options, &(&1.id == id))
      "Note for #{option.label}"
    end

    defp editor_label(flow) do
      case QuestionFlow.current(flow).type do
        "number" -> "Number"
        "text" -> "Your answer"
        _ -> "Other answer"
      end
    end

    defp submit_key(flow), do: Map.get(flow, :submit_key, "Enter")

    defp tab_labels(flow) do
      flow.questions
      |> Enum.with_index(1)
      |> Enum.map(fn {question, index} ->
        marker = if Map.has_key?(flow.answers, question.id), do: "✓", else: "·"
        "#{index} #{marker}"
      end)
    end

    defp body_sections(%{review?: true} = flow, look, width, _visual) do
      heading = [line(review_heading(flow), look.prompt), line("")]

      answers =
        flow.questions
        |> Enum.with_index()
        |> Enum.flat_map(fn {question, index} ->
          selected? = flow.review_index == index
          question_text = trim("#{index + 1}. #{question.text}", width - 2)
          style = if Map.has_key?(flow.answers, question.id), do: look.answer, else: look.hint

          title =
            line(
              "#{if(selected?, do: "›", else: " ")} #{question_text}",
              selected_style(selected?, look)
            )

          answer = review_answer(flow, question) |> String.replace(~r/[[:cntrl:]]/u, " ")

          rows =
            {"    ", style}
            |> Wrap.field({answer, style}, width)
            |> Enum.map(&line(plain(&1), style))

          [title | rows]
        end)

      submit =
        line(
          "#{if(flow.review_index == length(flow.questions), do: "›", else: " ")} #{submit_label(flow)}",
          selected_style(flow.review_index == length(flow.questions), look)
        )

      [{heading ++ answers ++ [line(""), submit], :plain}]
    end

    defp body_sections(flow, look, width, visual) do
      question = QuestionFlow.current(flow)
      prompt = glyph_rows(question.text, width)

      inline =
        if visual, do: Enum.flat_map(visual.lines, &glyph_rows(plain(&1), width)), else: []

      answers =
        if question.type in ~w(text number) do
          [{[line("Type your answer below.", look.hint)], :plain}]
        else
          notes =
            other_lines(flow, question, look, width) ++
              question_note_lines(flow, question, look, width)

          option_sections(flow, question, look, width) ++ [{notes, :plain}]
        end

      [
        {Enum.map(prompt, &line(&1.text, look.prompt)), prompt},
        {Enum.map(inline, &line(&1.text)), inline},
        {[line("")], :plain}
      ] ++ answers
    end

    defp visual(%{review?: true}), do: nil

    defp visual(flow) do
      question = QuestionFlow.current(flow)
      option = Enum.at(question.options, flow.selected)
      diagram = (option && option.diagram) || question.diagram
      preview = option && option.preview

      if is_binary(diagram) or is_binary(preview) do
        title =
          if option && (is_binary(option.diagram) or is_binary(preview)),
            do: " Example · #{trim(option.label, 24)} ",
            else: " Shared diagram "

        %{title: title, lines: diagram_lines(diagram) ++ preview_lines(preview)}
      end
    end

    defp glyph_rows(text, width) do
      text
      |> String.split("\n")
      |> Enum.flat_map(fn logical ->
        logical
        |> chunks(width)
        |> Enum.with_index()
        |> Enum.map(fn {text, index} ->
          %{text: text, prefix: 0, join: if(index == 0, do: "\n", else: "")}
        end)
      end)
    end

    defp chunks("", _width), do: [""]

    defp chunks(text, width) do
      {head, tail} = Width.split(text, max(width, 1))
      if tail == "", do: [head], else: [head | chunks(tail, width)]
    end

    defp diagram_lines(nil), do: []
    defp diagram_lines(diagram), do: diagram |> String.split("\n") |> Enum.map(&line/1)
    defp preview_lines(nil), do: []
    defp preview_lines(preview), do: [line("")] ++ Enum.map(String.split(preview, "\n"), &line/1)

    defp option_sections(flow, question, look, width) do
      question.options
      |> Enum.with_index()
      |> Enum.flat_map(fn {option, index} ->
        rows = option_line(flow, question, option, index, look, width)
        section = {rows, {:option, option}}

        note =
          if question.type == "single_choice",
            do: QuestionFlow.note_text(flow, option.id),
            else: ""

        if note == "" or flow.selected != index,
          do: [section],
          else: [section, {[line(trim("      ↳ #{note}", width), look.answer)], :plain}]
      end)
    end

    defp question_note_lines(flow, %{type: type}, look, width)
         when type in ~w(multi_select ranking) do
      note = QuestionFlow.note_text(flow)
      if note == "", do: [], else: [line(trim("  Note: #{note}", width), look.answer)]
    end

    defp question_note_lines(_flow, _question, _look, _width), do: []

    defp option_line(flow, question, option, index, look, width) do
      selected? = flow.selected == index
      marker = if selected?, do: "›", else: " "

      checked = option_marker(flow, question, option)
      style = selected_style(selected?, look)
      marker_style = if selected? or checked in [" ", "[ ]"], do: style, else: look.answer
      wrapped_option(option, width, "#{marker} #{checked} ", {style, look.hint, marker_style})
    end

    # Measure and paint the same wrapped spans. The gutter stays outside
    # the wrap so a copied continuation never picks up the choice marker.
    defp wrapped_option(
           option,
           width,
           prefix,
           {style, hint, marker} \\ {%Style{}, %Style{}, %Style{}}
         ) do
      detail = if option.description, do: " — #{option.description}", else: ""
      prefix = if Width.of(prefix) < width, do: prefix, else: ""
      indent = Width.of(prefix)
      padding = String.duplicate(" ", indent)

      [{option.label, style}, {detail, hint}]
      |> Wrap.wrap(max(width - indent, 1))
      |> Enum.with_index()
      |> Enum.map(fn {row, i} ->
        gutter = if i == 0, do: prefix, else: padding
        %{row | spans: [Span.new(gutter, style: marker) | row.spans]}
      end)
    end

    defp selected_line(lines) do
      Enum.find_index(lines, fn row -> String.starts_with?(hd(row.spans).content, "›") end) || 0
    end

    defp body_scroll(flow, lines, height) do
      selected = selected_line(lines)

      max_scroll = max(length(lines) - height, 0)
      min(max(max(selected - div(height, 2), 0) + Map.get(flow, :body_scroll, 0), 0), max_scroll)
    end

    defp option_marker(flow, %{type: "ranking"} = question, option) do
      case QuestionFlow.rank_for(flow, question.id, option.id) do
        nil -> "[ ]"
        rank -> "[#{rank}]"
      end
    end

    defp option_marker(flow, %{type: "multi_select"} = question, option) do
      if selected_option?(flow, question, option), do: "[x]", else: "[ ]"
    end

    defp option_marker(flow, question, option) do
      if selected_option?(flow, question, option), do: "✓", else: " "
    end

    defp selected_option?(flow, question, option),
      do: option.id in (get_in(flow.answers, [question.id, "selected"]) || [])

    defp other_lines(_flow, %{type: "ranking"}, _look, _width), do: []
    defp other_lines(_flow, %{allow_other?: false}, _look, _width), do: []

    defp other_lines(flow, question, look, width) do
      selected? = flow.selected == length(question.options)
      marker = if selected?, do: "›", else: " "
      answer = if selected?, do: QuestionFlow.other_text(flow), else: ""

      row =
        line(
          trim("#{marker}   Other · type your own answer", width),
          selected_style(selected?, look)
        )

      if answer == "",
        do: [row],
        else: [row, line(trim("      ↳ #{answer}", width), look.answer)]
    end

    defp footer_text(%{review?: true} = flow) do
      action = if flow.review_index == length(flow.questions), do: "confirm", else: "edit answer"
      "↑↓ choose · #{submit_key(flow)} #{action} · Tab questions · Esc #{back_label(flow)}"
    end

    defp footer_text(%{kind: :mcp} = flow),
      do: "↑↓ choose · #{submit_key(flow)} selects · Tab questions · Esc returns to servers"

    defp footer_text(flow) do
      key = submit_key(flow)

      action =
        case QuestionFlow.current(flow).type do
          "multi_select" -> "Space checks boxes · #{key} continues"
          "ranking" -> "Press 1–6 to rank each item · #{key} continues"
          _choice -> "#{key} selects"
        end

      "↑↓ choose · #{action} · n adds note · Tab questions · Ctrl+Shift+C copy · PgUp/PgDn scroll · Esc cancels"
    end

    defp back_label(%{kind: :mcp}), do: "returns to servers"
    defp back_label(_), do: "cancels"

    # A compact summary occupies one span. Keep line breaks in the editor
    # and the submitted answer, where Shift+Enter put them.
    defp trim(text, width) do
      text |> String.replace(~r/[\r\n]+/, " ") |> String.slice(0, max(width, 1))
    end

    defp title(%{kind: :mcp}), do: " Add MCP server · review before saving "
    defp title(_flow), do: " ask_user · review before sending "
    defp review_heading(%{kind: :mcp}), do: "Review server configuration"
    defp review_heading(_flow), do: "Review your answers"

    defp submit_label(%{kind: :mcp} = flow),
      do: if(MCPForm.scope(flow) == "session", do: "Connect once", else: "Save server")

    defp submit_label(_flow), do: "Submit answers"

    defp review_answer(flow, question) do
      cond do
        flow.errors[question.id] -> "Needs attention · " <> flow.errors[question.id]
        flow[:kind] == :mcp -> MCPForm.summary(flow, question)
        true -> QuestionFlow.summary(flow, question)
      end
    end

    defp status(%{notice: text} = flow, rect, look) when is_binary(text) do
      style = if flow[:busy?], do: look.activity, else: look.error
      [{%Paragraph{text: Responsive.fit(text, rect.width), style: style}, rect}]
    end

    defp status(_, _, _), do: []

    defp line(content, style \\ %Style{}), do: Line.new([Span.new(content, style: style)])
    defp selected_style(true, look), do: look.focus
    defp selected_style(false, look), do: look.text
  end
end
