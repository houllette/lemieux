if Code.ensure_loaded?(ExRatatui.Text.Line) do
  defmodule Lemieux.TUI.TranscriptSpacing do
    @moduledoc """
    One blank row between transcript groups, shared by live delivery and
    replay. Output stays attached to its call and consecutive exploration
    details stay together. Spaces are actual rows so scrolling, selection
    and links count the same cells that the screen draws.
    """

    alias Lemieux.TUI.Blocks
    alias Lemieux.TUI.ToolText

    @doc "Separates chronological rows from each other and the preceding row."
    @spec separate(rows :: [term()], previous :: term()) :: [term()]
    def separate(rows, previous), do: Enum.reverse(newest_first(rows, previous))

    @doc "Separates chronological rows directly into the live transcript's newest-first order."
    @spec newest_first(rows :: [term()], previous :: term()) :: [term()]
    def newest_first(rows, previous) do
      {separated, _last} =
        Enum.reduce(rows, {[], previous}, fn row, {acc, previous} ->
          if boundary?(row, previous) and not blank?(previous),
            do: {[row, {:space, ""} | acc], row},
            else: {[row | acc], row}
        end)

      separated
    end

    # A blank paragraph already provides the group gap. Adding a spacer
    # after a model's trailing newline produced the observed double spacing.
    defp blank?({:model, text}), do: String.trim(text) == ""
    defp blank?(_row), do: false

    defp boundary?(_row, nil), do: false
    defp boundary?(_row, {:space, _text}), do: false
    defp boundary?({:command, _}, _previous), do: true
    defp boundary?({:background_result, _}, _previous), do: true

    defp boundary?({:tool_heading, id, _kind, _verb, _subject}, previous),
      do: is_nil(id) or ToolText.call_id(previous) != id

    defp boundary?({:tool_heading, id, :run, _verb, _subject, _spans}, previous),
      do: ToolText.call_id(previous) != id

    defp boundary?({:tool_question, id, _text}, previous), do: ToolText.call_id(previous) != id

    defp boundary?({:you, _text}, previous),
      do: Blocks.model_row?(previous) or tool_group?(previous) or match?({:lmx, _}, previous)

    defp boundary?({:you, :first, text}, previous), do: boundary?({:you, text}, previous)

    defp boundary?(row, previous), do: Blocks.model_row?(row) and tool_group?(previous)

    defp tool_group?({:subagent_child, _child}), do: true
    defp tool_group?({:background_result, _}), do: true
    defp tool_group?({:subagent_summary, _status, _text}), do: true
    defp tool_group?({:summary, _text}), do: true
    defp tool_group?({:compact_result, _text}), do: true
    defp tool_group?({:command, _}), do: true
    defp tool_group?(row), do: ToolText.row?(row)
  end
end
