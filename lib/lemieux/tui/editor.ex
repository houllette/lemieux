if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Editor do
    @moduledoc "Programmatic replacements for the shared textarea reference."

    alias ExRatatui.CellSession
    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Widgets.Textarea

    @doc "Moves the caret to a visible cell, optionally extending the native selection."
    @spec place_cursor(
            input :: reference(),
            width :: pos_integer(),
            height :: pos_integer(),
            x :: non_neg_integer(),
            y :: non_neg_integer(),
            mode :: :move | :select
          ) :: :ok
    def place_cursor(input, width, height, x, y, mode \\ :move) do
      # The NIF exposes neither hit testing nor its viewport offset. Ask its
      # renderer instead: the same editor reference retains the real scroll
      # position and handles word wrapping, tabs and Unicode. Arrow movement
      # preserves the draft and undo history. Work is limited to the visible
      # viewport, rather than walking from the beginning of a long draft.
      modifiers = if mode == :select, do: ["shift"], else: []
      align_grapheme(input, "right", modifiers)
      session = CellSession.new(width, height)

      widget = %Textarea{
        state: input,
        wrap_mode: :word_or_glyph,
        cursor_style: %Style{bg: {:rgb, 1, 2, 3}}
      }

      rect = %Rect{x: 0, y: 0, width: width, height: height}

      try do
        position = caret(session, widget, rect)
        direction = if position > {y, x}, do: "left", else: "right"

        if mode == :move and position == {y, x} do
          # Even a click at the existing caret must clear a keyboard or
          # mouse selection. The editor cancels it on plain arrow motion.
          before = ExRatatui.textarea_cursor(input)
          ExRatatui.textarea_handle_key(input, "left")

          if ExRatatui.textarea_cursor(input) != before,
            do: ExRatatui.textarea_handle_key(input, "right")
        else
          seek(
            {session, widget, rect, modifiers},
            {y, x},
            position,
            direction,
            width * height * 4 + 1
          )
        end
      after
        CellSession.close(session)
      end

      :ok
    end

    defp seek(_view, target, target, _direction, _remaining), do: :ok
    defp seek(_view, _target, _position, _direction, 0), do: :ok

    defp seek({session, widget, rect, modifiers} = view, target, position, direction, remaining) do
      before = ExRatatui.textarea_cursor(widget.state)
      ExRatatui.textarea_handle_key(widget.state, direction, modifiers)
      align_grapheme(widget.state, direction, modifiers)
      next = caret(session, widget, rect)
      after_cursor = ExRatatui.textarea_cursor(widget.state)

      cond do
        before == after_cursor ->
          :ok

        direction == "left" and next <= target ->
          :ok

        overshot?(direction, next, target, position) ->
          reverse = if direction == "right", do: "left", else: "right"
          ExRatatui.textarea_handle_key(widget.state, reverse, modifiers)
          align_grapheme(widget.state, reverse, modifiers)

          :ok

        true ->
          seek(view, target, next, direction, remaining - 1)
      end
    end

    # The native cursor counts code points. Never leave a click between a
    # base and its combining mark, or inside an emoji sequence.
    defp align_grapheme(input, direction, modifiers) do
      {row, column} = ExRatatui.textarea_cursor(input)
      text = input |> ExRatatui.textarea_get_value() |> String.split("\n") |> Enum.at(row)

      boundaries = [
        0 | text |> String.graphemes() |> Enum.scan(0, &(length(String.codepoints(&1)) + &2))
      ]

      boundary =
        if direction == "right",
          do: Enum.find(boundaries, &(&1 >= column)),
          else: boundaries |> Enum.take_while(&(&1 <= column)) |> List.last()

      if boundary != column do
        Enum.each(1..abs(boundary - column), fn _ ->
          ExRatatui.textarea_handle_key(input, direction, modifiers)
        end)
      end
    end

    defp overshot?("right", next, target, position), do: next > target or next < position
    defp overshot?("left", next, _target, position), do: next > position

    defp caret(session, widget, rect) do
      :ok = CellSession.draw(session, [{widget, rect}])

      cell =
        session
        |> CellSession.take_cells()
        |> Map.fetch!(:cells)
        |> Enum.find(&(&1.bg == {:rgb, 1, 2, 3}))

      {cell.row, cell.col}
    end

    # Setting a textarea value reconstructs its Rust-side editor and puts the
    # caret at the beginning. Clear first, then insert at the caret, so a
    # replacement lands at the end even for multiline history.
    @doc false
    @spec replace(reference(), String.t()) :: :ok
    def replace(input, value) do
      :ok = ExRatatui.textarea_set_value(input, "")
      ExRatatui.textarea_insert_str(input, value)
    end
  end
end
