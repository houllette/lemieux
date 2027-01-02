# Completion widgets depend on the optional terminal package. Keep this adapter
# absent when an embedding host installs Lemieux without the TUI dependency.
if Code.ensure_loaded?(ExRatatui.Layout.Rect) do
  defmodule Lemieux.TUI.CompletionMenu do
    @moduledoc """
    Draws a bounded suggestion menu from choices the TUI has already prepared.

    The caller owns query matching, selection changes, and the session. This
    module owns only menu geometry, the visible slice, labels, tabs, and the
    counts on its borders. Slicing here, rather than letting Ratatui scroll a
    full list independently, keeps the hidden-option counts equal to the rows
    actually drawn. A model's personal-choice separator occupies an extra row
    but is never a selectable option.
    """

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Text
    alias ExRatatui.Text.Line
    alias ExRatatui.Text.Span
    alias ExRatatui.Widgets.Block
    alias ExRatatui.Widgets.Clear
    alias ExRatatui.Widgets.List, as: CommandList
    alias ExRatatui.Widgets.Paragraph
    alias ExRatatui.Widgets.Tabs
    alias Lemieux.TUI.ModelChoices
    alias Lemieux.TUI.Responsive
    alias Lemieux.TUI.Takeover
    alias Lemieux.TUI.Theme
    alias Lemieux.TUI.Width
    alias Lemieux.TUI.WizardStyle

    @completion_rows 20

    @doc "Whether a menu can show a selectable row, its border and any tabs."
    @spec fits?(pane :: Rect.t(), tabbed? :: boolean()) :: boolean()
    def fits?(pane, tabbed?),
      do: pane.width >= 14 and pane.height >= if(tabbed?, do: 4, else: 3)

    @doc "Count only selectable items. A divider can occupy a second line."
    @spec page(widgets :: list()) :: non_neg_integer()
    def page(widgets) do
      Enum.find_value(widgets, 0, fn
        {%CommandList{items: items, selected: n}, _} when is_integer(n) -> length(items)
        _ -> nil
      end)
    end

    @doc "Map a visible row back to its original index without activating it."
    @spec target(widgets :: list(), event :: map(), selected :: non_neg_integer()) :: term()
    def target(widgets, event, selected) do
      Enum.find_value(widgets, fn {widget, area} ->
        if Takeover.inside?(event, area), do: hit(widget, area, event, selected)
      end)
    end

    defp hit(%CommandList{items: items, selected: visible}, area, event, selected)
         when is_integer(visible) do
      if Takeover.inside?(event, Takeover.tray_inner(area)),
        do: row(items, event.y - area.y - 1, selected - visible)
    end

    defp hit(%Paragraph{text: "[" <> _}, _, _, _), do: :accept_completion
    defp hit(_, _, _, _), do: nil

    defp row([], _, _), do: nil
    defp row(_, offset, _) when offset < 0, do: nil
    defp row(_, 0, index), do: {:completion, index}

    defp row([%Text{lines: lines} | items], offset, index),
      do: row(items, offset - length(lines), index + 1)

    defp row([_ | items], offset, index), do: row(items, offset - 1, index + 1)

    @doc """
    Returns the popup widgets for prepared choices, or none when space is too small.

    `opts` carries what the caller already decided — `:tabs`, `:tab`,
    `:tab_rows`, `:selected`, `:gap_after` and `:accent` — and `:theme`, the
    palette a deprecated model's badge is drawn from: the dark one when
    absent. With tabs, `:tab_label` turns a tab into its title (the model
    picker's route labels by default), `:noun` is what the list holds
    (`"models"`) and `:tab_hint` says how to switch (`"shift-tab routes"`).
    """
    @spec render(matches :: [map()], panes :: map(), opts :: keyword()) :: [{term(), Rect.t()}]
    def render(matches, %{transcript: pane, input: input}, opts) do
      tabs = Keyword.fetch!(opts, :tabs)
      tab_rows = if tabs == [], do: 0, else: 1
      noun = Keyword.get(opts, :noun, "models")

      if hidden?(matches, tabs, pane) do
        []
      else
        total = length(matches)
        gap_after = Keyword.fetch!(opts, :gap_after)
        gap_rows = if is_integer(gap_after), do: 1, else: 0

        desired_rows =
          if tabs == [], do: total + gap_rows, else: Keyword.fetch!(opts, :tab_rows)

        content_height =
          max(desired_rows, 1)
          |> min(@completion_rows)
          |> min(max(pane.height - 2 - tab_rows, 1))

        height = content_height + 2 + tab_rows
        y = completion_y(pane, input, height)
        selected = if total > 0, do: min(Keyword.fetch!(opts, :selected), total - 1)

        {items, visible_selection, above, below} =
          completion_window(
            matches,
            selected,
            content_height,
            gap_after,
            Keyword.get_lazy(opts, :theme, &Theme.default/0),
            Keyword.fetch!(opts, :accent),
            noun
          )

        area = %Rect{x: pane.x, y: y, width: pane.width, height: height}
        list_area = %Rect{area | y: y + tab_rows, height: height - tab_rows}
        accent = Keyword.fetch!(opts, :accent)

        markers = completion_overflow_titles(above, below, pane.width)

        list = %CommandList{
          items: items,
          selected: visible_selection,
          highlight_symbol: "› ",
          # Ratatui applies selected-row foreground after span styles. Leave
          # it unset for a deprecated model so its red badge remains red.
          highlight_style: completion_highlight(accent, Enum.at(matches, selected || 0)),
          scroll_padding: 0,
          block: %Block{
            title:
              picker_title(opts[:title], pane.width, markers) ||
                completion_title(
                  selected,
                  length(items),
                  total,
                  tabs,
                  noun,
                  Keyword.get(opts, :tab_hint, "shift-tab routes")
                ),
            titles: markers,
            borders: [:all],
            border_type: :rounded
          }
        }

        [{%Clear{}, area}] ++
          completion_tabs(
            tabs,
            Keyword.fetch!(opts, :tab),
            Keyword.get(opts, :tab_label, &ModelChoices.tab_label/1),
            accent,
            pane,
            y
          ) ++
          [{list, list_area}]
      end
    end

    defp hidden?([], [], _), do: true
    defp hidden?(_, tabs, pane), do: not fits?(pane, tabs != [])

    defp completion_y(pane, input, height) do
      if pane.y >= input.y + input.height,
        do: pane.y,
        else: pane.y + max(pane.height - height, 0)
    end

    defp completion_items(matches, gap_after, first, theme, selected, accent) do
      matches
      |> Enum.with_index(first)
      |> Enum.map(fn {match, index} ->
        # A deprecated badge retains its alert colour under selection, so
        # that row cannot use a foreground highlight. Accent its prefix here.
        colour =
          if index == selected and Map.get(match, :deprecated?, false),
            do: accent,
            else: Theme.completion_colour(theme, index)

        style = %Style{fg: colour}
        completion_item(match, index == gap_after, theme, style)
      end)
    end

    defp completion_window([], _selected, _rows, _gap_after, _theme, _accent, noun),
      do: {["No matching #{noun}"], nil, 0, 0}

    defp completion_window(matches, selected, rows, gap_after, theme, accent, _noun) do
      total = length(matches)

      heights =
        0..(total - 1)
        |> Enum.map(fn index -> if index == gap_after and rows > 1, do: 2, else: 1 end)
        |> List.to_tuple()

      padding = if selected < total - 1 and rows > elem(heights, selected), do: 1, else: 0
      first = completion_first(heights, selected, rows - padding, selected + 1)
      count = completion_count(heights, first, rows, total)

      items =
        matches
        |> Enum.slice(first, count)
        |> completion_items(gap_after, first, theme, selected, accent)

      {items, selected - first, first, total - first - count}
    end

    defp completion_first(_heights, -1, _remaining, first), do: first

    defp completion_first(heights, index, remaining, first) do
      cost = elem(heights, index)

      if cost <= remaining,
        do: completion_first(heights, index - 1, remaining - cost, index),
        else: first
    end

    defp completion_count(_heights, index, _remaining, total) when index >= total, do: 0

    defp completion_count(heights, index, remaining, total) do
      cost = elem(heights, index)

      if cost <= remaining,
        do: 1 + completion_count(heights, index + 1, remaining - cost, total),
        else: 0
    end

    defp picker_title(nil, _, _), do: nil

    defp picker_title(title, width, markers) do
      above =
        Enum.find_value(markers, "", fn marker ->
          if marker.position == :top, do: marker.content
        end)

      Responsive.fit(title, width - 2 - Width.of(above))
    end

    defp completion_overflow_titles(above, below, width) when width < 72 do
      for {n, arrow, position} <- [{above, "↑", :top}, {below, "↓", :bottom}], n > 0 do
        %Block.Title{content: " #{arrow} #{n} ", position: position, alignment: :right}
      end
    end

    defp completion_overflow_titles(above, below, _) do
      completion_overflow_title(above, :above) ++ completion_overflow_title(below, :below)
    end

    defp completion_overflow_title(0, _direction), do: []

    defp completion_overflow_title(count, :above) do
      [
        %Block.Title{
          content: " ↑ #{count} more #{option_word(count)} above ",
          position: :top,
          alignment: :right
        }
      ]
    end

    defp completion_overflow_title(count, :below) do
      [
        %Block.Title{
          content: " ↓ #{count} more #{option_word(count)} below ",
          position: :bottom,
          alignment: :right
        }
      ]
    end

    defp option_word(1), do: "option"
    defp option_word(_count), do: "options"

    defp completion_tabs([], _tab, _label, _accent, _pane, _y), do: []

    defp completion_tabs(tabs, tab, label, accent, pane, y) do
      tab_area = %Rect{x: pane.x + 1, y: y, width: max(pane.width - 2, 1), height: 1}

      [
        {%Tabs{
           titles: Enum.map(tabs, label),
           selected: Enum.find_index(tabs, &(&1 == tab)),
           highlight_style: WizardStyle.bold(accent),
           divider: "│"
         }, tab_area}
      ]
    end

    defp completion_title(_selected, _shown, 0, _tabs, _noun, _hint), do: " no matches "

    defp completion_title(selected, shown, total, [], _noun, _hint),
      do: completions_title(selected, shown, total)

    defp completion_title(_selected, shown, total, _tabs, noun, hint) when shown >= total,
      do: " #{noun} · #{hint} "

    defp completion_title(selected, _shown, total, _tabs, noun, hint),
      do: " #{noun} #{selected + 1}/#{total} · #{hint} "

    defp completion_item(match, false, theme, style), do: completion_label(match, theme, style)

    defp completion_item(match, true, theme, style) do
      line = completion_label(match, theme, style)
      Text.new([line, Line.new([])])
    end

    # The badge is in the alert voice: red in the dark palette, as it always
    # was, and in the light one a red that reads on white (5.4:1), where the
    # named `:red` it used to be is whatever red the terminal's palette holds,
    # which no theme could re-pick and `mono` could not take away.
    defp completion_label(%{label: label, deprecated?: true}, theme, style) do
      prefix = String.replace_suffix(label, "deprecated", "")

      Line.new([
        Span.new(prefix, style: style),
        Span.new("deprecated", style: %Style{fg: theme.voices.alert})
      ])
    end

    defp completion_label(%{label: label}, _theme, style),
      do: Line.new([Span.new(label, style: style)])

    defp completion_highlight(_accent, %{deprecated?: true}), do: %Style{modifiers: [:bold]}
    defp completion_highlight(accent, _match), do: WizardStyle.bold(accent)

    defp completions_title(_selected, shown, total) when shown >= total, do: " completions "

    defp completions_title(selected, _shown, total),
      do: " completions #{selected + 1}/#{total} "
  end
end
