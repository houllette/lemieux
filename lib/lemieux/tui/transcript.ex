# Transcript mutation and viewport anchoring share one row calculation.
if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Transcript do
    @moduledoc "Maintains newest-first transcript rows and anchored scroll and selection state."

    alias Lemieux.TUI.Blocks
    alias Lemieux.TUI.RichText
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.Selection
    alias Lemieux.TUI.ToolText
    alias Lemieux.TUI.TranscriptSpacing
    alias Lemieux.TUI.Window

    # Depth is measured from the bottom. If the live strip takes another
    # row, keep the top row in place by moving the bottom up one as well.
    @doc false
    @spec hold_viewport(reply :: tuple(), previous :: map()) :: tuple()
    def hold_viewport({:noreply, %{scroll: scroll} = state}, %{scroll: before} = previous)
        when before > 0 and scroll > 0 do
      delta = Screen.visible(previous) - Screen.visible(state)
      {:noreply, %{state | scroll: max(scroll + delta, 0)}}
    end

    def hold_viewport(reply, _previous), do: reply

    # Streamed text extends the answer being written: the fragments are arbitrary,
    # and one row each would be unreadable. A fragment's own newlines are the model's
    # though — the paragraphs of the answer — so concatenating through them would
    # turn a whole reply into one line that wraps as a single block.
    @doc false
    @spec write(map(), String.t()) :: map()
    def write(state, text) do
      case String.split(text, "\n") do
        [only] ->
          extend(state, only)

        [first | rest] ->
          Enum.reduce(rest, extend(state, first), &say(&2, :model, &1))
      end
    end

    @doc false
    @spec extend(map(), String.t()) :: map()
    def extend(state, ""), do: state

    # The line being written grows in place. Anything else at the head — a
    # tool row, a closed block — means the answer continues on a new line.
    def extend(%{lines: [head | rest]} = state, text) do
      if Blocks.open?(head) do
        grown = Blocks.extend(head, text)

        %{state | lines: [grown | rest]}
        |> hold_change([head], [grown])
      else
        say(state, :model, text)
      end
    end

    def extend(state, text), do: say(state, :model, text)

    # A model line is pushed raw and classified when the next one begins;
    # `Lemieux.TUI.Blocks` says why nothing can be known about a line before
    # then. Every other voice closes the line above it first, for the same
    # reason: a fence the model never closed is closed by whatever comes next.
    @doc false
    @spec say(map(), atom(), String.t()) :: map()
    def say(state, :model, text) do
      text
      |> String.split("\n")
      |> Enum.reduce(state, fn line, state -> state |> close_line() |> push_model(line) end)
    end

    def say(state, who, text) do
      state = finish_line(state)
      lines = for line <- String.split(text, "\n"), do: {who, line}
      lines = TranscriptSpacing.separate(lines, List.first(state.lines))
      %{state | lines: Enum.reverse(lines, state.lines)} |> hold_change([], lines)
    end

    defp push_model(state, line) do
      state =
        case TranscriptSpacing.separate([{:model, line}], List.first(state.lines)) do
          [{:space, ""}, _row] -> append_rows(state, [{:space, ""}])
          _rows -> state
        end

      {count, row} = Blocks.start_line(state.lines, line)
      {removed, rest} = Enum.split(state.lines, count)
      %{state | lines: [row | rest]} |> hold_change(removed, [row])
    end

    # Classifies the line being written, now that something else is about to follow
    # it. What it replaces is the newest rows, so everything older moves by exactly
    # the difference in their height — the same arithmetic as an append, through
    # `hold_change/3`.
    @doc false
    @spec close_line(map()) :: map()
    def close_line(%{lines: lines} = state) do
      replace_head(state, Blocks.close(lines, Screen.theme(state)))
    end

    @doc false
    @spec finish_line(map()) :: map()
    def finish_line(%{lines: lines} = state),
      do: replace_head(state, Blocks.finish(lines, Screen.theme(state)))

    defp replace_head(%{lines: lines} = state, replacement) do
      case replacement do
        {0, []} ->
          state

        {count, replacement} ->
          {replaced, rest} = Enum.split(lines, count)
          %{state | lines: replacement ++ rest} |> hold_change(replaced, replacement)
      end
    end

    @doc false
    @spec append_rows(map(), list()) :: map()
    def append_rows(state, []), do: state

    def append_rows(state, lines) do
      state = finish_line(state)
      lines = TranscriptSpacing.separate(lines, List.first(state.lines))
      %{state | lines: Enum.reverse(lines, state.lines)} |> hold_change([], lines)
    end

    @doc false
    @spec complete_tasks(state :: map(), results :: [map()]) :: map()
    def complete_tasks(state, results) do
      updated = ToolText.complete_tasks(state.lines, results)

      Enum.zip(state.lines, updated)
      |> Enum.reduce(state, fn
        {same, same}, state -> state
        {old, new}, state -> update_call(state, ToolText.call_id(old), [new])
      end)
    end

    @doc false
    @spec update_call(state :: map(), id :: String.t(), replacement :: list()) :: map()
    def update_call(state, id, replacement) do
      {newer, rest} = Enum.split_while(state.lines, &(ToolText.call_id(&1) != id))
      {removed, older} = Enum.split_while(rest, &(ToolText.call_id(&1) == id))

      if removed == [],
        do: append_rows(state, replacement),
        else: splice(state, newer, removed, Enum.reverse(replacement), older)
    end

    @doc false
    @spec splice(
            state :: map(),
            newer :: list(),
            removed :: list(),
            replacement :: list(),
            older :: list()
          ) :: map()
    def splice(
          %{scroll: 0, selection: nil, terminal: %{link_press: nil}} = state,
          newer,
          removed,
          replacement,
          older
        ) do
      %{
        state
        | lines: newer ++ replacement ++ older,
          terminal: %{state.terminal | row_cache: drop_cached(state.terminal.row_cache, removed)}
      }
    end

    def splice(state, newer, removed, replacement, older) do
      below = count_rows(state, newer)
      removed_count = count_rows(state, removed)
      delta = count_rows(state, replacement) - removed_count

      scroll =
        if state.scroll > 0 and state.scroll >= below,
          do: max(below, state.scroll + delta),
          else: state.scroll

      %{
        state
        | lines: newer ++ replacement ++ older,
          scroll: scroll,
          selection: splice_selection(state.selection, below, removed_count, delta),
          terminal: %{
            state.terminal
            | row_cache: drop_cached(state.terminal.row_cache, removed),
              link_press: splice_link(state.terminal.link_press, below, removed_count, delta)
          }
      }
    end

    defp drop_cached(nil, _removed), do: nil

    defp drop_cached(%{rows: cached} = row_cache, removed),
      do: %{row_cache | rows: Map.drop(cached, removed)}

    defp count_rows(state, lines), do: Enum.reduce(lines, 0, &(rows(state, &1) + &2))
    defp splice_selection(nil, _below, _removed, _delta), do: nil

    defp splice_selection(selection, below, removed, delta) do
      {first, _column} = selection.anchor
      {last, _column} = selection.cursor

      if removed > 0 and max(first, last) >= below and min(first, last) < below + removed,
        do: nil,
        else: %{
          selection
          | anchor: splice_point(selection.anchor, below + removed, delta),
            cursor: splice_point(selection.cursor, below + removed, delta)
        }
    end

    defp splice_point({depth, column}, boundary, delta) when depth >= boundary,
      do: {max(depth + delta, 0), column}

    defp splice_point(point, _boundary, _delta), do: point

    defp splice_link(nil, _below, _removed, _delta), do: nil

    defp splice_link({_target, {depth, _column}}, below, removed, _delta)
         when removed > 0 and depth >= below and depth < below + removed, do: nil

    defp splice_link({target, point}, below, removed, delta),
      do: {target, splice_point(point, below + removed, delta)}

    # At the live edge the frame renderer alone needs the wrapped height. Measuring
    # both versions of the growing line on every token makes a long line quadratic.
    defp hold_change(%{scroll: 0, selection: nil} = state, _removed, _added), do: state

    defp hold_change(state, removed, added),
      do: held(state, count_rows(state, added) - count_rows(state, removed))

    # Every path that changes what is below the reader goes through here, so "hold
    # your place while the model talks" is one rule rather than one per caller. It is
    # also the one place the rows a selection names move: further from the newest row
    # by exactly `added`, so the highlight follows its own text through a streaming
    # answer. See `Lemieux.TUI.Window.hold/2`.
    defp held(state, 0), do: state

    defp held(state, added),
      do: %{
        state
        | scroll: Window.hold(state.scroll, added),
          selection: Selection.deepen(state.selection, added)
      }

    @doc false
    @spec rows(map(), term()) :: non_neg_integer()
    def rows(state, line),
      do: length(RichText.lines([line], Screen.columns(state), Screen.theme(state)))
  end
end
