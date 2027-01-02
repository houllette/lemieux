if Code.ensure_loaded?(ExRatatui.Text.Line) do
  defmodule Lemieux.TUI.RichText.Wrap do
    @moduledoc false

    alias ExRatatui.Style
    alias ExRatatui.Text.{Line, Span}
    alias Lemieux.TUI.RichText.Inline
    alias Lemieux.TUI.Width

    # Too narrow for a hanging indent to leave room for words: below this the
    # gutter is drawn inline and the text wraps under it like any other.
    @hanging_minimum 6

    @doc "Wraps styled segments to `width` columns, collapsing whitespace runs."
    @spec wrap(styled :: [{String.t(), Inline.style()}], width :: pos_integer()) :: [Line.t()]
    def wrap(styled, width) do
      case styled |> chars() |> collapse_whitespace() do
        [] -> [line([], blank_style(styled))]
        chars -> chars |> wrapped(width, []) |> Enum.map(&line(&1, %Style{}))
      end
    end

    @doc "Wraps styled segments with a hanging gutter on the first and continuation rows."
    @spec hanging(
            styled :: [{String.t(), Inline.style()}],
            first :: {String.t(), Style.t()},
            rest :: {String.t(), Style.t()},
            width :: pos_integer()
          ) :: [Line.t()]
    def hanging(styled, first, rest, width) do
      {gutter_text, _style} = first
      inner = width - Width.of(gutter_text)

      if inner < @hanging_minimum do
        wrap([first | styled], width)
      else
        styled
        |> wrap(inner)
        |> Enum.with_index()
        |> Enum.map(&guttered(&1, first, rest))
      end
    end

    @doc "Keep explicit lines and indentation in a field, wrapping words under the value."
    @spec field(
            label :: {String.t(), Style.t()},
            value :: {String.t(), Style.t()},
            width :: pos_integer()
          ) :: [Line.t()]
    def field({label, _} = heading, {_, style} = value, width) do
      gutter = Width.of(label)
      inner = width - gutter

      if inner < @hanging_minimum do
        wrap([heading], width) ++ preserve([value], width)
      else
        [value]
        |> chars()
        |> segments()
        |> Enum.flat_map(fn
          [] -> [line([], style)]
          chars -> Enum.map(wrapped(chars, inner, [], :field), &line(&1, style))
        end)
        |> Enum.with_index()
        |> Enum.map(&guttered(&1, heading, {String.duplicate(" ", gutter), style}))
      end
    end

    @doc "Wraps styled segments to `width` columns while preserving exact whitespace and newlines."
    @spec preserve(styled :: [{String.t(), Style.t()}], width :: pos_integer()) :: [Line.t()]
    def preserve(styled, width) do
      case chars(styled) do
        [] -> [line([], blank_style(styled))]
        chars -> chars |> segments() |> Enum.flat_map(&preserved(&1, width))
      end
    end

    @doc "Expands styled text segments into `{grapheme, style}` pairs."
    @spec chars(styled :: [{String.t(), Inline.style()}]) :: [{String.t(), Inline.style()}]
    def chars(styled) do
      Enum.flat_map(styled, fn {content, style} ->
        Enum.map(String.graphemes(content), &{&1, style})
      end)
    end

    @doc "Collapses whitespace runs to single spaces and trims outer whitespace."
    @spec collapse_whitespace(chars :: [{String.t(), Inline.style()}]) :: [
            {String.t(), Inline.style()}
          ]
    def collapse_whitespace(chars) do
      chars
      |> Enum.reduce([], fn {char, style}, acc ->
        cond do
          not whitespace?(char) -> [{char, style} | acc]
          acc == [] -> acc
          match?([{" ", _style} | _rest], acc) -> acc
          true -> [{" ", style} | acc]
        end
      end)
      |> drop_trailing_space()
      |> Enum.reverse()
    end

    @doc "Returns how many leading styled graphemes fit within `width` terminal columns."
    @spec fitting(chars :: [{String.t(), Inline.style()}], width :: non_neg_integer()) ::
            non_neg_integer()
    def fitting(chars, width), do: Width.fit(chars, width, &elem(&1, 0))

    @doc "Builds a `Line` from styled grapheme pairs, coalescing adjacent equal styles."
    @spec line(chars :: [{String.t(), Inline.style()}], style :: Style.t()) :: Line.t()
    def line([], style), do: Line.new([Span.new("", style: style)])

    def line(chars, _style) do
      spans =
        chars
        |> Enum.reduce([], fn {char, style}, acc ->
          case acc do
            [{chunks_rev, ^style} | rest] -> [{[char | chunks_rev], style} | rest]
            _otherwise -> [{[char], style} | acc]
          end
        end)
        |> Enum.reverse()
        |> Enum.map(fn {chunks_rev, style} ->
          chunks_rev |> Enum.reverse() |> IO.iodata_to_binary() |> span(style)
        end)

      Line.new(spans)
    end

    defp span(content, {:link, style, target}),
      do: Map.put(Span.new(content, style: style), :link_target, target)

    defp span(content, style), do: Span.new(content, style: style)

    defp guttered({line, 0}, {text, style}, _rest),
      do: %{line | spans: [Span.new(text, style: style) | line.spans]}

    defp guttered({line, _index}, _first, {text, style}),
      do: %{line | spans: [Span.new(text, style: style) | line.spans]}

    defp preserved([], _width), do: [line([], %Style{})]

    defp preserved(chars, width),
      do: chars |> by_columns(width, []) |> Enum.map(&line(&1, %Style{}))

    defp by_columns([], _width, rows), do: Enum.reverse(rows)

    defp by_columns(chars, width, rows) do
      {row, rest} = Enum.split(chars, fitting(chars, width))
      by_columns(rest, width, [row | rows])
    end

    defp segments(chars) do
      {last, rest} =
        Enum.reduce(chars, {[], []}, fn
          {"\n", _style}, {segment, segments} -> {[], [Enum.reverse(segment) | segments]}
          char, {segment, segments} -> {[char | segment], segments}
        end)

      Enum.reverse([Enum.reverse(last) | rest])
    end

    defp whitespace?(<<b::8>>) when b < 128, do: b in [?\s, ?\t, ?\n, ?\r, ?\v, ?\f]
    defp whitespace?("\r\n"), do: true
    defp whitespace?(char), do: Regex.match?(~r/\A\s\z/u, char)

    defp drop_trailing_space([{" ", _style} | rest]), do: rest
    defp drop_trailing_space(chars), do: chars

    defp wrapped(chars, width, rows, mode \\ :paragraph)
    defp wrapped([], _width, rows, _mode), do: Enum.reverse(rows)

    defp wrapped(chars, width, rows, mode) do
      {row, rest} = take_row(chars, width, mode)
      wrapped(rest, width, [row | rows], mode)
    end

    # A row is what fits in `width` columns, broken back to its last space
    # when the grapheme after it would not fit. Split rather than counted:
    # the rest of a long paragraph is never measured to wrap one row of it.
    defp take_row(chars, width, mode) do
      case Enum.split(chars, fitting(chars, width)) do
        {row, []} ->
          {row, []}

        {row, [next | _after] = rest} ->
          case last_space(row ++ [next]) do
            nil ->
              hard_break(row, rest, mode)

            index ->
              {Enum.take(chars, index), Enum.drop(chars, index + 1)}
          end
      end
    end

    # In a field, leave a trailing filename intact if a path separator
    # offers a break in the second half of the row. Keep the slash itself.
    defp hard_break(row, rest, :field) do
      size = length(row)

      case Enum.find_index(Enum.reverse(row), &(elem(&1, 0) == "/")) do
        offset when is_integer(offset) and offset <= div(size, 2) ->
          {prefix, suffix} = Enum.split(row, size - offset)
          {prefix, suffix ++ rest}

        _otherwise ->
          {row, rest}
      end
    end

    defp hard_break(row, rest, :paragraph), do: {row, rest}

    defp last_space(chars) do
      chars
      |> Enum.with_index()
      |> Enum.reduce(nil, fn
        {{" ", _style}, index}, _last -> index
        {_char, _index}, last -> last
      end)
    end

    defp blank_style([{_content, style} | _rest]), do: style
    defp blank_style([]), do: %Style{}
  end
end
