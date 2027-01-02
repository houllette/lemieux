if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Inspector.View do
    @moduledoc false

    alias ExRatatui.Text.{Line, Span}
    alias ExRatatui.Widgets.{LineGauge, Paragraph, Scrollbar}
    alias Lemieux.TUI
    alias Lemieux.TUI.{CommandPalette, Responsive, RichText, Screen, Takeover, Width, WizardStyle}
    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.Wizard.{Input, View}

    @doc "Measure visible report rows, detail pages and actions for the available width."
    @spec build(state :: TUI.t(), panes :: map()) :: map()
    def build(%{modal: %{loading: message} = m} = state, panes) do
      area = Takeover.area(panes, 5)
      inner = Takeover.tray_inner(area)
      look = WizardStyle.for_state(state)

      widget = %Paragraph{
        text:
          Wrap.wrap(
            [
              {Screen.printable(message), look.text},
              {"  #{Input.dismiss_label(state)} close", look.hint}
            ],
            max(1, inner.width)
          )
      }

      %{
        area: area,
        title: " #{Screen.printable(m.title)} ",
        look: look,
        items: [{nil, widget, inner}]
      }
    end

    def build(%{modal: m} = state, panes) do
      area = Takeover.area(panes, height(m))
      inner = Takeover.tray_inner(area)
      look = WizardStyle.for_state(state)
      row = Enum.at(m.rows, m.index)
      count = length(m.rows)
      title = " #{Screen.printable(m.title)} · #{if(row, do: m.index + 1, else: 0)}/#{count} "
      body = Takeover.rows(inner, 2, max(inner.height - 3, 0))

      base = %{
        area: area,
        title: title,
        look: look,
        page: body.height,
        action: nil,
        offset: 0,
        last: 0,
        scrolling?: false
      }

      if body.height > 0 and inner.width >= 20 do
        {view, content} = content(base, body, state, row, count)
        tabs = tabs(m, Takeover.rows(inner, 0, 1), look)

        search =
          if m.query == "",
            do:
              WizardStyle.field("Find  ", "Type to filter", inner.width, look.prompt, look.hint),
            else: WizardStyle.field("Find  ", m.query, inner.width, look.prompt, look.text)

        filter = {nil, search, Takeover.rows(inner, 1, 1)}
        {action, buttons} = footer(state, view, Takeover.rows(inner, inner.height - 1, 1))
        Map.merge(view, %{action: action, items: tabs ++ [filter] ++ content ++ buttons})
      else
        Map.put(base, :items, [
          enlarge(state, look, inner)
        ])
      end
    end

    defp enlarge(state, look, rect),
      do:
        {nil,
         %Paragraph{text: "Enlarge · #{Input.dismiss_label(state)} close", style: look.warning},
         rect}

    defp height(%{compact?: true}), do: 14

    defp height(%{detail?: false, rows: [_, _ | _] = rows}) when length(rows) <= 8,
      do: min(16, 11 + length(rows))

    defp height(_), do: 32

    defp tabs(m, rect, look) do
      labels = Enum.map(m.sections, &elem(&1, 0))
      width = min(div(rect.width, length(labels)), 16)

      for {tab, i} <- Enum.with_index(labels) do
        style =
          if tab == m.tab, do: %{look.focus | modifiers: [:bold, :underlined]}, else: look.hint

        {{:tab, tab},
         %Paragraph{text: Responsive.fit(Screen.printable(tab), width - 1), style: style},
         %{rect | x: rect.x + width * i, width: width}}
      end
    end

    defp content(view, body, _state, nil, _count) do
      {view,
       [
         {nil,
          %Paragraph{text: "No matches · Ctrl-U clears the filter", style: view.look.warning},
          body}
       ]}
    end

    defp content(view, body, state, row, count) do
      full? = state.modal.detail? or count == 1
      wide? = body.width >= 68
      left = if wide?, do: min(div(body.width * 45, 100), 54), else: body.width

      cond do
        full? ->
          details(%{view | scrolling?: true}, state, row, body)

        wide? ->
          list = list(state.modal, %{body | width: left}, view.look)
          side = %{body | width: body.width - left - 2, x: body.x + left + 2}
          {view, details} = details(view, state, row, side)
          {view, list ++ details}

        true ->
          {%{view | action: :details}, list(state.modal, body, view.look)}
      end
    end

    defp list(m, area, look) do
      visible = View.visible(m.rows, m.index, area.height)
      first = elem(hd(visible), 1)

      rows =
        for {item, index} <- visible do
          {marker, style} = WizardStyle.selection(m.index == index, look)
          style = if index == m.index, do: style, else: Map.get(look, item[:role], style)
          width = area.width - 4
          label = label(item, width)
          gap = String.duplicate(" ", max(min(div(width, 2), 15) - Width.of(label), 1))
          summary = Responsive.fit(subtitle(item, width), width - Width.of(label <> gap))

          line =
            Line.new([
              Span.new(marker <> label, style: style),
              Span.new(gap <> summary, style: look.hint)
            ])

          {{:row, index}, %Paragraph{text: [line]}, Takeover.rows(area, index - first, 1)}
        end

      rows ++ scrollbar(area, first, length(m.rows), look)
    end

    defp label(%{tail?: true, label: text}, width),
      do: Responsive.fit_tail(Screen.printable(text), width)

    defp label(item, width), do: Responsive.fit(Screen.printable(item.label), width)

    defp subtitle(%{detail: {:command, command}}, width) when width < 40,
      do: command.guide.group

    defp subtitle(item, _), do: Screen.printable(item.summary)

    defp details(view, state, row, area) do
      lines = lines(row.detail, state, area.width - 1, view.look)
      last = max(length(lines) - area.height, 0)
      offset = min(last, state.modal.offset)
      visible = Enum.slice(lines, offset, area.height)
      body = %Paragraph{text: Enum.map(visible, &paragraph_line/1)}

      gauges =
        for {%LineGauge{} = gauge, row} <- Enum.with_index(visible) do
          rect = Takeover.rows(area, row, 1)
          {nil, gauge, %{rect | width: rect.width - 1}}
        end

      action = action(row, state.modal, view, last - offset)

      updated = %{view | offset: offset, last: last, action: action}

      {updated,
       [{:details, body, area} | gauges ++ scrollbar(area, offset, length(lines), view.look)]}
    end

    defp paragraph_line(%LineGauge{}), do: Line.new([Span.new("")])
    defp paragraph_line(line), do: line

    # The action belongs to the displayed row. If a destination is longer
    # than the pane, Enter opens and pages the details before it can commit.
    defp action(_, _, %{scrolling?: false}, remaining) when remaining > 0, do: :details
    defp action(%{run: _}, _, _, remaining) when remaining > 0, do: :more
    defp action(%{run: run}, _, _, _), do: {:run, run}
    defp action(%{fill: text}, _, _, _), do: {:fill, text}
    defp action(%{copy: _}, _, %{scrolling?: true}, _), do: :copy
    defp action(_, %{detail?: true}, _, _), do: :back
    defp action(_, _, %{scrolling?: true}, _), do: nil
    defp action(_, _, _, _), do: :details

    defp lines({:command, item}, state, width, look),
      do: CommandPalette.detail_rows(state, item, width, look)

    defp lines(parts, _, width, look) do
      Enum.flat_map(parts, fn
        {:gauge, ratio} ->
          [
            %LineGauge{
              ratio: ratio,
              label: "",
              filled_style: look.focus,
              unfilled_style: look.border
            }
          ]

        {:field, key, value} ->
          Wrap.field(
            {Screen.printable(key) <> "  ", look.activity},
            {Screen.printable_lines(value), look.text},
            width
          )

        {:raw, text} ->
          text
          |> Screen.printable_lines()
          |> String.split("\n")
          |> Enum.flat_map(&RichText.literal(&1, width, look.text))

        {role, text} ->
          Wrap.wrap([{Screen.printable_lines(text), Map.fetch!(look, role)}], width)
      end)
    end

    defp scrollbar(area, position, length, look) when length > area.height do
      widget = %Scrollbar{
        content_length: length,
        viewport_content_length: area.height,
        position: position,
        track_style: look.border,
        thumb_style: look.activity
      }

      [{nil, widget, %{area | x: area.x + area.width - 1, width: 1}}]
    end

    defp scrollbar(_, _, _, _), do: []

    defp footer(state, view, rect) do
      key = Input.submit_label(state)

      label =
        case view.action do
          {:fill, _} -> "[#{key} Fill]"
          {:run, {_, name}} -> "[#{key} #{name}]"
          :more -> "[#{key} More]"
          :details -> "[#{key} Details]"
          :back -> "[← List]"
          :copy -> "[#{key} Copy]"
          _ -> ""
        end

      if Width.of(label) > rect.width do
        {nil, [enlarge(state, view.look, rect)]}
      else
        {view.action, controls(state, view, rect, label)}
      end
    end

    defp controls(state, view, rect, label) do
      width = Width.of(label)

      button =
        {view.action, %Paragraph{text: label, style: view.look.primary}, %{rect | width: width}}

      rest = %{rect | x: rect.x + width, width: rect.width - width}

      hint = state.modal.notice || hint(view, state, rest.width - 2)

      help =
        {nil, %Paragraph{text: Responsive.fit("  " <> hint, rest.width), style: view.look.hint},
         rest}

      [button, help]
    end

    defp hint(view, %{modal: m} = state, width) do
      close = if m.compact?, do: "cancel", else: "close"
      tabs = if length(m.sections) > 1, do: "#{Input.complete_label(state)} sections"
      clear = if m.query != "", do: "Ctrl-U clear"
      back = if m.detail? and length(m.rows) > 1 and view.action != :back, do: "← list"

      ["#{Input.dismiss_label(state)} #{close}", back, tabs, clear | navigation(view, m)]
      |> Responsive.hints(width)
    end

    defp navigation(%{scrolling?: true, last: n}, _) when n > 0, do: ["↑↓ scroll"]
    defp navigation(%{scrolling?: true}, _), do: []
    defp navigation(_, %{compact?: true}), do: ["↑↓ select", "→ details"]
    defp navigation(_, _), do: ["PgUp/PgDn", "→ details"]

    @doc "Draw the report at its measured list and detail offsets."
    @spec render(view :: map()) :: list()
    def render(view), do: View.render(view.area, view.title, view.look, view.items)

    @doc "Resolve a click against visible sections, rows, details and footer actions."
    @spec hit(view :: map(), event :: map()) :: term()
    def hit(view, event), do: View.hit(view.items, event)
  end
end
