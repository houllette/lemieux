if Code.ensure_loaded?(ExRatatui.Text.Line) do
  defmodule Lemieux.TUI.RichText.Table do
    @moduledoc false

    alias ExRatatui.Style
    alias ExRatatui.Text.{Line, Span}
    alias Lemieux.TUI.RichText.Inline
    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.Theme
    alias Lemieux.TUI.Width

    # A table cell is never squeezed below this; the ellipsis needs a cell.
    @cell_minimum 3

    @doc "Renders a Markdown pipe table to fixed-height `Line` rows within `width` columns."
    @spec render(table :: map(), width :: pos_integer(), theme :: Theme.t()) :: [Line.t()]
    def render(%{header: header, aligns: aligns, rows: rows}, width, theme) do
      all = if header, do: [header | rows], else: rows
      columns = all |> Enum.map(&length/1) |> Enum.max(fn -> 0 end)

      if columns == 0 do
        [Wrap.line([], %Style{})]
      else
        aligns = pad_list(aligns || [], columns, :left)
        cells = Enum.map(all, &table_cells(&1, columns, theme))
        widths = cells |> natural_widths(columns) |> fit_widths(width - 2 * (columns - 1))
        {head, body} = if header, do: Enum.split(cells, 1), else: {[], cells}

        Enum.map(head, &table_row(&1, widths, aligns, width, [:bold])) ++
          header_rule(header, widths, width, theme) ++
          Enum.map(body, &table_row(&1, widths, aligns, width, []))
      end
    end

    defp header_rule(nil, _widths, _width, _theme), do: []

    defp header_rule(_header, widths, width, theme) do
      text = Enum.map_join(widths, "  ", &String.duplicate("─", &1))
      [Line.new([Span.new(String.slice(text, 0, width), style: %Style{fg: theme.blocks.rule})])]
    end

    defp table_cells(row, columns, theme) do
      row
      |> pad_list(columns, "")
      |> Enum.map(fn cell ->
        cell
        |> Inline.parse(%Style{fg: theme.text.plain}, theme)
        |> Wrap.chars()
        |> Wrap.collapse_whitespace()
      end)
    end

    defp natural_widths(cells, columns) do
      for column <- 0..(columns - 1) do
        cells
        |> Enum.map(&breadth(Enum.at(&1, column)))
        |> Enum.max(fn -> 1 end)
        |> max(1)
      end
    end

    defp breadth(chars), do: Enum.reduce(chars, 0, &(&2 + Width.grapheme(elem(&1, 0))))

    defp fit_widths(widths, available) do
      if Enum.sum(widths) <= available or Enum.all?(widths, &(&1 <= @cell_minimum)) do
        widths
      else
        widest = widths |> Enum.with_index() |> Enum.max_by(fn {w, _i} -> w end) |> elem(1)

        widths
        |> List.update_at(widest, &(&1 - 1))
        |> fit_widths(available)
      end
    end

    defp table_row(cells, widths, aligns, width, modifiers) do
      separator = {"  ", %Style{}}

      cells
      |> Enum.zip(Enum.zip(widths, aligns))
      |> Enum.map(fn {chars, {cell_width, align}} ->
        chars |> clip(cell_width) |> aligned(cell_width, align) |> emphasised(modifiers)
      end)
      |> Enum.intersperse([separator])
      |> List.flatten()
      |> then(&Enum.take(&1, Wrap.fitting(&1, width)))
      |> Wrap.line(%Style{})
    end

    defp clip(chars, cell_width) do
      if breadth(chars) <= cell_width do
        chars
      else
        keep = if cell_width > 1, do: Wrap.fitting(chars, cell_width - 1), else: 0
        {kept, [{_char, style} | _rest]} = Enum.split(chars, keep)
        kept ++ [{"…", style}]
      end
    end

    defp aligned(chars, cell_width, align) do
      missing = max(cell_width - breadth(chars), 0)
      pad = fn count -> List.duplicate({" ", %Style{}}, count) end

      case align do
        :right -> pad.(missing) ++ chars
        :centre -> pad.(div(missing, 2)) ++ chars ++ pad.(missing - div(missing, 2))
        _left -> chars ++ pad.(missing)
      end
    end

    defp emphasised(chars, []), do: chars

    defp emphasised(chars, modifiers),
      do: Enum.map(chars, fn {char, style} -> {char, Inline.modifiers(style, modifiers)} end)

    defp pad_list(list, length, _filler) when length(list) >= length, do: Enum.take(list, length)
    defp pad_list(list, length, filler), do: list ++ List.duplicate(filler, length - length(list))
  end
end
