if Code.ensure_loaded?(ExRatatui.Text.Line) do
  defmodule Lemieux.TUI.Snippets do
    @moduledoc "Source-to-cell metadata for snippet copying; frames never become source."
    alias ExRatatui.Style
    alias ExRatatui.Text.Line
    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.Width

    # A message has one frame, but keep its source lines separate so a
    # viewport at the end of a long pasted log only renders the visible tail.
    @doc false
    @spec message(text :: String.t()) :: [
            {:you, String.t()} | {:you, :first | :body | :last, String.t()}
          ]
    def message(text) do
      case String.split(text, "\n") do
        [single] ->
          [{:you, single}]

        [first | rest] ->
          {last, middle} = List.pop_at(rest, -1)
          [{:you, :first, first} | Enum.map(middle, &{:you, :body, &1})] ++ [{:you, :last, last}]
      end
    end

    @doc false
    @spec prose(text :: String.t(), width :: pos_integer(), style :: Style.t()) :: [Line.t()]
    def prose(text, width, style) do
      text |> String.graphemes() |> Enum.map(&{&1, style}) |> wrap(width, :word)
    end

    @doc false
    @spec render(
            text :: String.t(),
            spans :: list() | nil,
            width :: pos_integer(),
            background :: term()
          ) :: [Line.t()]
    def render(text, spans, width, background) do
      styled =
        if is_list(spans) and Enum.map_join(spans, & &1.content) == text,
          do:
            Enum.flat_map(spans, fn span ->
              Enum.map(String.graphemes(span.content), &{&1, span.style})
            end),
          else: Enum.map(String.graphemes(text), &{&1, %Style{}})

      styled
      |> Enum.map(fn {source, style} -> {source, %{style | bg: background}} end)
      |> wrap(width, :glyph)
    end

    defp wrap(styled, width, mode) do
      {rows, row, _used} =
        Enum.reduce(styled, {[], [], 0}, fn {source, style}, {rows, row, used} ->
          display = display(source, width)
          size = Width.of(display)

          cell = %{
            source: source,
            display: display,
            width: size,
            style: style
          }

          if used > 0 and used + size > width do
            {carry, finished} = break_row(mode, row, cell)

            {[Enum.reverse(finished) | rows], [cell | carry],
             size + Enum.sum_by(carry, & &1.width)}
          else
            {rows, [cell | row], used + size}
          end
        end)

      rows = Enum.reverse([Enum.reverse(row) | rows])

      last = length(rows) - 1

      Enum.with_index(rows, fn cells, index ->
        line = styled_line(cells)
        Map.put(line, :copy, %{cells: cells, continuation?: index < last})
      end)
    end

    defp display("\t", width), do: String.duplicate(" ", min(width, 4))
    defp display(source, 1), do: if(Width.of(source) > 1, do: "…", else: source)
    defp display(source, _width), do: source

    # Keep the break space in the copy map. Dropping it would concatenate
    # the words on either side when the selection rejoins soft wraps.
    defp break_row(:word, row, %{source: next, width: size}) when next not in [" ", "\t"] do
      {carry, finished} = Enum.split_while(row, &(&1.source not in [" ", "\t"]))

      if Enum.any?(finished, &(&1.source not in [" ", "\t"])) and
           Enum.sum_by(finished, & &1.width) >= size,
         do: {carry, finished},
         else: {[], row}
    end

    defp break_row(_mode, row, _next), do: {[], row}

    defp styled_line([]), do: Line.new([])
    defp styled_line(cells), do: Wrap.line(Enum.map(cells, &{&1.display, &1.style}), %Style{})

    @doc "Returns the whole source block under a wrapped transcript point, including its frame."
    @spec at(
            lines :: list(),
            point :: {non_neg_integer(), non_neg_integer()},
            renderer :: (term() -> list())
          ) :: term()
    def at(lines, {depth, _column}, renderer), do: find_block(lines, 0, nil, depth, renderer)

    defp find_block([], _offset, _open, _depth, _renderer), do: nil
    defp find_block(_rows, offset, nil, depth, _renderer) when offset > depth, do: nil

    defp find_block([row | rest], offset, open, depth, renderer) do
      next = offset + length(renderer.(row))

      case block_row(row, offset, next, open, depth) do
        {:found, target} -> target
        {:continue, open} -> find_block(rest, next, open, depth, renderer)
      end
    end

    defp block_row({:you, text}, offset, next, _open, depth)
         when depth >= offset and depth < next,
         do: {:found, {:snippet, {offset, next}, text}}

    defp block_row({:you, :last, text}, offset, _next, _open, _depth),
      do: {:continue, {offset, [text]}}

    defp block_row({:you, :body, text}, _offset, _next, {bottom, source}, _depth),
      do: {:continue, {bottom, [text | source]}}

    defp block_row({:you, :first, text}, _offset, next, {bottom, source}, depth)
         when depth >= bottom and depth < next,
         do: {:found, {:snippet, {bottom, next}, Enum.join([text | source], "\n")}}

    defp block_row({:you, :first, _text}, _offset, _next, _open, _depth), do: {:continue, nil}

    defp block_row({:model_fence, :close, _language, _fence}, offset, _next, _open, _depth),
      do: {:continue, {offset, []}}

    defp block_row({:model_code, _language, text, _spans}, offset, _next, nil, _depth),
      do: {:continue, {offset, [text]}}

    defp block_row(
           {:model_code, _language, text, _spans},
           _offset,
           _next,
           {bottom, source},
           _depth
         ),
         do: {:continue, {bottom, [text | source]}}

    defp block_row(
           {:model_fence, :open, _language, _fence},
           _offset,
           next,
           {bottom, source},
           depth
         )
         when depth >= bottom and depth < next,
         do: {:found, {:snippet, {bottom, next}, Enum.join(source, "\n")}}

    defp block_row({:model_fence, :open, _language, _fence}, _offset, _next, _open, _depth),
      do: {:continue, nil}

    defp block_row(_row, _offset, _next, open, _depth), do: {:continue, open}
  end
end
