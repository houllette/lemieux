if Code.ensure_loaded?(ExRatatui.CodeBlock) do
  defmodule Lemieux.TUI.Handoff do
    @moduledoc """
    Keeps an answer beside the outcome of its check or an authorized follow-up.

    While the agent works, tool calls stream normally, including approvals
    and failures. Once the follow-up settles, fold its routine tool rows into
    the heading. Keep findings, failed calls, questions and task names. The
    transcript, Tasks logs and the output pager are independent of this view.

    Live delivery splices only the completed group so an older selection or
    scroll position stays anchored. Replay resolves tool slots first, then
    applies the same fold in chronological order.
    """

    alias Lemieux.TUI.ToolText
    alias Lemieux.TUI.Transcript

    @doc "The end of an investigation, as recorded by the check that owns it."
    @spec boundary(entry :: map()) :: [term()]
    def boundary(%{payload: %{"value" => %{"last" => last}}}) when is_map(last) do
      case last do
        %{"review" => %{"outcome" => outcome}} -> [{:handoff_end, outcome}]
        %{"changes" => [_ | _]} -> [{:handoff_end, "changed"}]
        _ -> []
      end
    end

    def boundary(_entry), do: []

    @doc "Resolves the boundaries of the saved transcript before spacing."
    @spec replay(rows :: [term()], busy? :: boolean()) :: [term()]
    def replay(rows, busy?) do
      projected = Enum.reduce(rows, [], &push/2)
      rows = if busy?, do: projected, else: close(projected, nil)
      {resolved, _} = Enum.map_reduce(rows, busy?, &resolve_pending/2)
      Enum.reverse(resolved)
    end

    # A process can exit between a check's start and result receipts. Only
    # the latest turn in a busy session can still have a running check.
    defp resolve_pending({:verification, {:pending, id}, command}, false),
      do:
        {{:verification, id, "Verification incomplete · #{command} · no result recorded"}, false}

    defp resolve_pending(row, _) when elem(row, 0) in [:you, :verification, :handoff],
      do: {row, false}

    defp resolve_pending(row, busy?), do: {row, busy?}

    defp push({:handoff_end, outcome}, rows), do: close(rows, outcome)

    defp push({:verification, id, _} = row, rows) when is_binary(id) or is_integer(id) do
      case pending(rows, id) do
        {newer, [_pending | older]} -> [row | newer ++ older]
        _ -> [row | rows]
      end
    end

    defp push(row, rows) when elem(row, 0) in [:you, :handoff], do: [row | close(rows, nil)]
    defp push(row, rows), do: [row | rows]

    defp close(rows, outcome) do
      case fold(rows, outcome, [:handoff, :you, :summary, :verification]) do
        :keep -> rows
        {_removed, replacement, older} -> replacement ++ older
      end
    end

    @doc "Applies one live receipt, retiring its pending row when the result arrives."
    @spec verify(state :: map(), entry :: map(), rows :: [term()]) :: map()
    def verify(state, entry, rows) do
      case boundary(entry) do
        [{:handoff_end, outcome}] -> settle(state, outcome)
        [] -> state
      end
      |> show(rows)
    end

    defp show(state, [{:verification, id, _}] = result) when is_binary(id) or is_integer(id) do
      state =
        case pending(state.lines, id) do
          {newer, [pending | older]} -> Transcript.splice(state, newer, [pending], [], older)
          _ -> state
        end

      Transcript.append_rows(state, result)
    end

    defp show(state, rows), do: Transcript.append_rows(state, rows)

    # A notice or a reattached answer can appear while a check runs.
    defp pending(rows, id),
      do: Enum.split_while(rows, &(not match?({:verification, {:pending, ^id}, _}, &1)))

    @doc "Finishes only the latest open follow-up, never the original work."
    @spec settle(state :: map(), outcome :: String.t() | nil) :: map()
    def settle(state, outcome \\ nil) do
      # During a live check /status and other local commands can echo a
      # You block without starting a new turn. Only a durable user entry
      # is a turn boundary on replay.
      case fold(state.lines, outcome, [:handoff, :summary, :verification]) do
        :keep ->
          state

        {removed, replacement, older} ->
          Transcript.splice(state, [], removed, replacement, older)
      end
    end

    defp fold(rows, outcome, boundaries) do
      {recent, rest} = Enum.split_while(rows, &(elem(&1, 0) not in boundaries))

      case rest do
        [{:handoff, kind, _} = opening | older] when kind in [:review, :task] ->
          failed = for {:tool_output, id, _, :error, _} <- recent, into: MapSet.new(), do: id
          {kept, tools} = Enum.split_with(recent, &keep?(&1, failed))

          count =
            tools
            |> Enum.map(&ToolText.call_id/1)
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()
            |> length()

          heading = title(kind, outcome) <> activity(count)
          {recent ++ [opening], kept ++ [{:handoff, :settled, heading}], older}

        _other ->
          :keep
      end
    end

    defp keep?({:space, ""}, _failed), do: false

    defp keep?(row, _)
         when elem(row, 0) in [:tool_task, :tool_question, :tool_option, :tool_answer], do: true

    defp keep?(row, failed),
      do: not ToolText.row?(row) or MapSet.member?(failed, ToolText.call_id(row))

    defp title(:review, "changed"), do: "Revised answer · workspace changed"
    defp title(:review, "unchanged"), do: "Findings · no further edits"
    defp title(:review, "unknown"), do: "Findings · workspace changes unconfirmed"
    defp title(:review, _), do: "Verification follow-up"
    defp title(:task, "changed"), do: "Follow-up · workspace changed"
    defp title(:task, _), do: "Follow-up · new results"

    defp activity(0), do: ""
    defp activity(1), do: " · 1 tool · Ctrl-O output"
    defp activity(count), do: " · #{count} tools · Ctrl-O output"
  end
end
