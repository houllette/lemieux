if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Assistant do
    @moduledoc """
    Projects the saved assistant entry for live delivery and replay.

    Deltas are lossy. A zero-height row marks where the draft started so a
    tool streaming output, or a notice expiring elsewhere in the transcript,
    cannot move the replacement onto the wrong answer. The marker is removed
    at commit. Only the entry ID survives, to make redelivery idempotent.
    """

    alias Lemieux.TUI.Blocks
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.Theme
    alias Lemieux.TUI.ToolText
    alias Lemieux.TUI.Transcript
    alias Lemieux.TUI.TranscriptSpacing

    @doc "Drops drafts from the previous session and remembers already projected entries."
    @spec restore(entries :: [map()]) :: map()
    def restore(entries) do
      ids = for %{type: :assistant, id: id} <- entries, into: %{}, do: {id, :committed}
      %{active: nil, ids: ids}
    end

    @doc "Starts or extends a provisional answer without writing through another speaker."
    @spec delta(state :: map(), id :: String.t(), text :: String.t()) :: map()
    def delta(state, _id, ""), do: state

    def delta(state, id, text) do
      assistants = state.session_view.assistants

      case assistants.ids[id] do
        nil ->
          state
          |> put_in([Access.key!(:session_view), :assistants], %{
            active: id,
            ids: Map.put(assistants.ids, id, :draft)
          })
          |> Transcript.append_rows([{:assistant_start, id}])
          |> Transcript.write(text)

        :draft ->
          # After another speaker takes the floor wait for the complete
          # entry. Appending here would split one draft across a tool card.
          if assistants.active == id and Blocks.model_row?(List.first(state.lines)),
            do: Transcript.write(state, text),
            else: state
      end
    end

    @doc "Uses the committed text even when none of its deltas reached this subscriber."
    @spec commit(state :: map(), id :: String.t(), payload :: map()) :: map()
    def commit(state, id, payload) do
      assistants = state.session_view.assistants
      rows = rows(payload, Screen.theme(state))

      state =
        case assistants.ids[id] do
          :draft -> replace(state, id, rows)
          nil -> insert(state, rows, Map.get(payload, "tool_calls", []))
        end

      active = if assistants.active == id, do: nil, else: assistants.active

      put_in(state.session_view.assistants, %{
        active: active,
        ids: Map.put(assistants.ids, id, :committed)
      })
    end

    defp replace(state, id, rows) do
      {recent, rest} = Enum.split_while(state.lines, &(&1 != {:assistant_start, id}))

      case rest do
        [marker | older] ->
          {draft, after_draft} = recent |> Enum.reverse() |> Enum.split_while(&draft_row?/1)

          if rows == draft do
            # An unchanged answer keeps selections and pending link clicks.
            Transcript.splice(state, recent, [marker], [], older)
          else
            substitute(state, after_draft, Enum.reverse(draft, [marker]), rows, older)
          end

        [] ->
          Transcript.append_rows(state, rows)
      end
    end

    defp draft_row?({:assistant_start, _}), do: false
    defp draft_row?(row), do: Blocks.model_row?(row)

    # The call can be announced before its assistant entry. If every delta
    # was dropped, the first announcement supplies the insertion point.
    defp insert(state, [], _calls), do: state

    defp insert(state, rows, [%{"id" => id} | _calls]) do
      {newer, rest} = Enum.split_while(state.lines, &(ToolText.call_id(&1) != id))

      case rest do
        [] ->
          Transcript.append_rows(state, rows)

        _found ->
          {call, older} = Enum.split_while(rest, &(ToolText.call_id(&1) == id))
          {headings, older} = Enum.split_while(older, &match?({:tool_heading, nil, _, _, _}, &1))
          substitute(state, Enum.reverse(newer ++ call ++ headings), [], rows, older)
      end
    end

    defp insert(state, rows, _calls), do: Transcript.append_rows(state, rows)

    # Re-evaluate the group gap on each side: a dropped final newline can
    # otherwise leave a double space above the next tool.
    defp substitute(state, following, draft, rows, older) do
      {before_gap, older} = Enum.split_while(older, &match?({:space, ""}, &1))
      {after_gap, following} = Enum.split_while(following, &match?({:space, ""}, &1))
      next = Enum.take(following, 1)
      replacement = TranscriptSpacing.separate(rows ++ next, List.first(older))
      replacement = Enum.drop(Enum.reverse(replacement), length(next))
      removed = after_gap ++ draft ++ before_gap
      Transcript.splice(state, Enum.reverse(following), removed, replacement, older)
    end

    @doc "The chronological rows of a complete or interrupted saved answer."
    @spec rows(payload :: map(), theme :: Theme.t()) :: [term()]
    def rows(payload, theme) do
      texts = for %{"type" => "text", "text" => text} <- Map.get(payload, "content", []), do: text

      if payload["partial"] == true do
        interrupted =
          for text <- texts, line <- String.split(text, "\n"), do: {:interrupted, line}

        interrupted ++
          [{:interrupted, "interrupted · this partial answer was kept, and is not sent back"}]
      else
        Enum.flat_map(texts, &Blocks.rows(&1, theme))
      end
    end
  end
end
