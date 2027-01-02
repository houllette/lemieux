# Durable transcript entries and live child events use the same row vocabulary.
# This projector owns their presentation, while the TUI callback owns mutable
# editor state, viewport anchoring, and live event delivery.
if Code.ensure_loaded?(ExRatatui.CodeBlock) do
  defmodule Lemieux.TUI.TranscriptPresentation do
    @moduledoc "Projects saved events into rows and formats delegation rows."

    alias Lemieux.Conversation
    alias Lemieux.Diagnostic
    alias Lemieux.Extensions.Verify
    alias Lemieux.ID.Shorthand
    alias Lemieux.Transcript
    alias Lemieux.TUI.Activity
    alias Lemieux.TUI.Assistant
    alias Lemieux.TUI.Handoff
    alias Lemieux.TUI.ReplayRows
    alias Lemieux.TUI.ReviewReport
    alias Lemieux.TUI.Snippets
    alias Lemieux.TUI.ToolText
    alias Lemieux.TUI.TranscriptSpacing
    alias Lemieux.Usage

    # The tag a shipped stop hook puts first so the model can tell which rule
    # spoke; the row's glyph already says the harness did.
    @hook_tag ~r/\A\[lmx [^\]\n]*\]\s*/

    @doc "Summarizes a finished delegation group."
    @spec group_summary(map()) :: String.t()
    def group_summary(%{"status" => status, "results" => results}) when is_list(results),
      do: "Subagents #{group_status(status)} · #{Activity.investigations(length(results))}"

    def group_summary(%{"status" => status}), do: "Subagents #{group_status(status)}"
    def group_summary(_payload), do: "Subagents finished"

    defp group_status("ok"), do: "complete"
    defp group_status(status), do: String.replace(status, "_", " ")

    @doc "Matches a child row by durable child ID."
    @spec child_row?(term(), term()) :: boolean()
    def child_row?({:subagent_child, %{id: id}}, id), do: true
    def child_row?(_row, _id), do: false

    # What a child was sent to do, short enough to sit on the end of its row.
    # The objective is prose a model wrote and can run to a paragraph.
    @brief_length 56

    @doc "Shortens a child objective for its transcript row."
    @spec brief(term()) :: String.t() | nil
    def brief(objective) when is_binary(objective) do
      collapsed = objective |> String.replace(~r/\s+/, " ") |> String.trim()

      if String.length(collapsed) > @brief_length,
        do: String.slice(collapsed, 0, @brief_length - 1) <> "…",
        else: collapsed
    end

    def brief(_objective), do: nil

    # A ULID in a row that scrolls past is nothing a person can act on, and telling
    # parallel scouts apart is this column's whole job. `Lemieux.ID.Shorthand`
    # derives a name from any id, so the same child is called the same thing in
    # every row about it without anything being stored. Kept beside the id, which is
    # what live updates and replay match on — two colliding names still keep
    # separate rows.
    @doc "Gives a child a stable short name from its ID."
    @spec child_name(term()) :: String.t()
    def child_name(%{} = payload), do: child_name(payload["child_id"])
    def child_name(child_id) when is_binary(child_id), do: Shorthand.of(child_id)
    def child_name(_missing), do: "child"

    @doc """
    Total reported tokens for one child, or nil when there is no measurement.

    Includes input, output and both cache counters. `Usage.sum/1` makes input
    disjoint from cached input first, so providers that include cache tokens
    in their input count do not make this badge count the same tokens twice.
    """
    @spec child_tokens(usage :: map() | nil) :: non_neg_integer() | nil
    def child_tokens(usage) when is_map(usage) do
      fields = [
        {"input_tokens", :input_tokens},
        {"output_tokens", :output_tokens},
        {"cache_read_tokens", :cache_read_tokens},
        {"cache_write_tokens", :cache_write_tokens}
      ]

      reported? =
        Enum.any?(fields, fn {key, atom} ->
          value = Map.get(usage, key) || Map.get(usage, atom)
          is_number(value) and value >= 0
        end)

      if reported? do
        total = Usage.sum([usage])
        Enum.sum(Enum.map(fields, fn {key, _atom} -> total[key] end))
      end
    end

    def child_tokens(_missing), do: nil

    # The failure flag lives on the result payload and nowhere else. Rows are
    # what survive into the transcript window, so it has to be read here or it
    # is lost by the time anything draws.
    @doc "Returns the tone of a recorded tool result."
    @spec tone(map()) :: :error | :ok
    def tone(%{"error" => true}), do: :error

    def tone(%{"name" => "bash", "structured_content" => %{"exit_status" => exit}})
        when is_integer(exit) and exit != 0, do: :error

    def tone(%{"name" => "bash", "structured_content" => %{"status" => "timed_out"}}), do: :error
    def tone(_payload), do: :ok

    @doc "Rebuilds the visible transcript rows from durable session entries."
    @spec lines([map()], map()) :: [term()]
    def lines(entries, view) do
      entries |> Verify.mark_legacy_feedback() |> newest_first(view) |> Enum.reverse()
    end

    @doc "Rebuilds rows directly in the order the live transcript stores them."
    @spec newest_first(entries :: [map()], view :: map()) :: [term()]
    def newest_first(entries, view) do
      initial = %{rows: ReplayRows.new(), calls: %{}, checks: []}

      entries
      |> Enum.reduce(initial, &transcript_entry(&1, &2, view))
      |> Map.fetch!(:rows)
      |> ReplayRows.chronological()
      |> Handoff.replay(Map.get(view, :busy?, false))
      |> TranscriptSpacing.newest_first(nil)
    end

    @doc "Uses optional human copy without replacing a notification's model evidence."
    @spec notification(value :: map()) :: {:lmx | :notice, String.t()}
    def notification(%{"display_text" => text}) when is_binary(text), do: {:lmx, text}
    def notification(value), do: {:notice, value["text"]}

    @doc "The same valid task cards update their originating rows and announce the result."
    @spec notification_view(value :: map()) :: {[map()], [term()]}
    def notification_view(value) do
      rows = notification_rows(value)
      {for({:background_result, result} <- rows, do: result), rows}
    end

    @doc "Native result cards, with readable legacy notification fallback."
    @spec notification_rows(value :: map()) :: [term()]
    def notification_rows(value) do
      cards =
        for %{"name" => name, "status" => status, "summary" => summary} = result <-
              List.wrap(value["background_results"]),
            is_binary(name) and is_binary(status) and is_binary(summary),
            is_nil(result["elapsed"]) or is_binary(result["elapsed"]),
            do: {:background_result, result}

      rows = if cards == [], do: update_text(value), else: cards

      if value["follow_up"] == true,
        do: [{:handoff, :task, "Follow-up · new results · answer pending"} | rows],
        else: rows
    end

    # A host can send log-sized text with no native card. Preserve the full
    # receipt on disk and keep the previous answer visible beside its update.
    defp update_text(%{"follow_up" => follows?} = value) do
      {text, link} = update_link(notification(value))
      prefix = if follows?, do: "", else: "Task update · "
      compact = text |> String.replace(~r/\s+/, " ") |> String.trim()

      summary =
        if String.length(compact) > 160,
          do: String.slice(compact, 0, 160) <> "… · full update in transcript",
          else: compact

      [{:lmx, prefix <> summary} | link]
    end

    defp update_text(value),
      do: value |> notification() |> then(fn {voice, text} -> split_lines(voice, text) end)

    # Watch receipts put the run URL on its own line. Clipping through a
    # URL leaves a clickable address that points to the wrong page.
    defp update_link({:lmx, text}) do
      case String.split(text, "\n", parts: 2) do
        [description, url] ->
          if String.match?(url, ~r/\Ahttps?:\/\/\S+\z/),
            do: {description, [{:lmx, url}]},
            else: {text, []}

        _single ->
          {text, []}
      end
    end

    defp update_link({_voice, text}), do: {text, []}

    defp transcript_entry(%{type: :assistant, payload: payload}, replay, view) do
      replay = append(replay, Assistant.rows(payload, view.theme))
      Enum.reduce(Map.get(payload, "tool_calls", []), replay, &announce(&2, &1, view))
    end

    defp transcript_entry(%{type: :tool_result, payload: payload}, replay, view) do
      id = payload["call_id"] || "tool"
      replay = ensure_call(replay, id, payload, view)
      {{call, slot}, calls} = Map.pop!(replay.calls, id)

      rows =
        case ToolText.result(call, payload, view.theme, view.renderers) do
          :none ->
            replay.rows

          {:output, output} ->
            ReplayRows.append(
              replay.rows,
              ToolText.output_rows(id, output, view.width, tone(payload))
            )

          {:answer, answer} ->
            ReplayRows.append(replay.rows, ToolText.answer_rows(id, answer))

          {:replace, rows} ->
            ReplayRows.replace_call(replay.rows, slot, rows)

          {:update, rows} ->
            ReplayRows.update_call(replay.rows, slot, rows)
        end

      %{replay | rows: ReplayRows.append(rows, diagnostic_hint(payload)), calls: calls}
    end

    defp transcript_entry(%{type: type, payload: payload}, replay, _view)
         when type in [:subagent_spawn, :subagent_result],
         do: %{replay | rows: ReplayRows.child(replay.rows, spawned_child(payload))}

    defp transcript_entry(
           %{
             type: :extension_state,
             payload: %{"namespace" => "lemieux.notification", "value" => value}
           },
           replay,
           _view
         ) do
      {results, rows} = notification_view(value)
      updated = ReplayRows.complete_tasks(replay.rows, results)
      append(%{replay | rows: updated}, rows)
    end

    defp transcript_entry(
           %{type: :extension_state, payload: %{"namespace" => "lemieux.verify"}} = entry,
           replay,
           _view
         ) do
      rows = verification_rows(entry, replay.checks)
      append(%{replay | checks: rows ++ replay.checks}, Handoff.boundary(entry) ++ rows)
    end

    defp transcript_entry(
           %{
             type: :extension_state,
             payload: %{"namespace" => "lemieux.review_result", "value" => report}
           },
           replay,
           _view
         ) do
      %{replay | rows: ReplayRows.update_last(replay.rows, &ReviewReport.project(&1, report))}
    end

    defp transcript_entry(entry, replay, _view), do: append(replay, entry_lines(entry))

    defp append(replay, rows), do: %{replay | rows: ReplayRows.append(replay.rows, rows)}

    defp ensure_call(replay, id, payload, view) do
      if Map.has_key?(replay.calls, id) do
        replay
      else
        call = %{
          "id" => id,
          "name" => payload["name"],
          "arguments" => payload["arguments"] || %{}
        }

        announce(replay, call, view)
      end
    end

    defp announce(replay, call, view) do
      previous = ReplayRows.last(replay.rows)

      chunk =
        ToolText.call(call, ToolText.exploration_head?([previous]), view.renderers, view.theme)
        |> ToolText.join_background(previous)

      {rows, slot} = ReplayRows.announce(replay.rows, chunk)
      %{replay | rows: rows, calls: Map.put(replay.calls, call["id"] || "tool", {call, slot})}
    end

    # The wizard submits host instructions on the user's behalf. Keep them
    # visible without giving them a copyable You frame on resume.
    defp user_rows(%{meta: %{"authored_ranges" => []}}, text), do: split_lines(:lmx, text)

    # The TUI sends shell results and undo notes ahead of the prompt. Keep
    # them visible on replay, outside the block a click copies. Only split
    # the exact suffix recorded by Effects.prompt_options/2.
    defp user_rows(%{meta: %{"authored_ranges" => [[start, size]]}}, text)
         when is_integer(start) and start >= 2 and is_integer(size) and size > 0 and
                start + size == byte_size(text) and binary_part(text, start - 2, 2) == "\n\n" do
      context = binary_part(text, 0, start - 2)
      source = binary_part(text, start, size)
      split_lines(:lmx, "Attached context\n" <> context) ++ Snippets.message(source)
    end

    defp user_rows(_entry, text), do: Snippets.message(text)

    # A message a stop hook sent the model is the harness talking, not the
    # person; `harness_lines/1` says it in that voice.
    defp entry_lines(%{type: :user, payload: %{"source" => "notification"}}), do: []

    defp entry_lines(%{type: :user, payload: %{"source" => "question_answer"} = payload}),
      do: [{:lmx, question_answer(payload)}]

    defp entry_lines(%{type: :user, payload: %{"text" => text}} = entry) do
      harness_lines(entry) || user_rows(entry, text)
    end

    defp entry_lines(%{
           type: :error,
           payload: %{"stop_reason" => reason, "max_turns" => _, "turns_taken" => _} = limit
         })
         when reason in ["max_turns", "no_progress"],
         do: [
           {:lmx, Conversation.loop_stop_message(limit) <> Conversation.turn_limit_hint(limit)}
         ]

    defp entry_lines(%{type: :error, payload: payload}) do
      message =
        case Diagnostic.from_payload(payload) do
          nil -> payload["reason"] || inspect(payload)
          diagnostic -> Diagnostic.message(diagnostic)
        end

      [{:lmx, "error: #{message}"}] ++ diagnostic_hint(payload)
    end

    defp entry_lines(%{
           id: id,
           type: :extension_state,
           payload: %{"namespace" => "lemieux.errors", "value" => %{"count" => count}}
         })
         when is_integer(count) and count > 0,
         do: [{:bug_summary, id, Diagnostic.summary(count)}]

    defp entry_lines(%{type: :cancelled}), do: [{:lmx, "— cancelled —"}]

    # The same rows the live screen draws, rebuilt from the entries that recorded the
    # same facts — a resumed delegation used to label three children with their
    # shared definition id and carry no brief. What cannot be rebuilt is the activity
    # line: a child's tool calls are in the *child's* transcript, which the parent
    # never saw.
    defp entry_lines(%{type: :subagent_group_result, payload: payload}),
      do: [{:subagent_summary, payload["status"] || "finished", group_summary(payload)}]

    defp entry_lines(_entry), do: []

    @doc "A deferred-answer receipt, keeping correlation data in the saved entry."
    @spec question_answer(payload :: map()) :: String.t()
    def question_answer(payload) do
      case get_in(payload, ["question_answer", "answer"]) do
        %{"status" => "timed_out"} -> "Optional question timed out."
        %{"status" => "cancelled"} -> "Optional question cancelled."
        _answer -> "Optional answer received."
      end
    end

    defp diagnostic_hint(payload) do
      case Diagnostic.from_payload(payload) do
        nil -> []
        diagnostic -> [{:bug_hint, diagnostic["id"], Diagnostic.hint()}]
      end
    end

    defp spawned_child(payload) do
      %{
        id: payload["child_id"],
        name: child_name(payload),
        kind: payload["definition_id"],
        goal: payload |> get_in(["task", "objective"]) |> brief(),
        status: payload["status"] || "queued",
        tokens: child_tokens(payload["usage"]),
        activity: nil,
        count: 1,
        text: nil
      }
    end

    defp split_lines(who, text) when is_binary(text),
      do: Enum.map(String.split(text, "\n"), &{who, &1})

    @doc "A compact check status shared by live and reopened transcripts."
    @spec verification_rows(Lemieux.Entry.t(), list()) :: [{:verification, term(), String.t()}]
    # Live rows arrive newest first. Replay keeps previous checks in that order
    # so a check that actually ran breaks a run of identical unavailable notices.
    def verification_rows(
          %{
            payload: %{
              "value" => %{"last" => %{"status" => "unavailable", "reason" => reason} = last}
            }
          },
          newest_first
        )
        when is_binary(reason) do
      row = {:verification, last["task_id"] || {:unavailable, reason}, verification_text(last)}
      previous = Enum.find(newest_first, &match?({:verification, _, _}, &1))
      if previous == row, do: [], else: [row]
    end

    def verification_rows(
          %{
            payload: %{
              "value" => %{"last" => %{"status" => "skipped", "changes" => [_ | _]} = last}
            }
          },
          lines
        ),
        do: check_row(last, lines)

    def verification_rows(
          %{payload: %{"value" => %{"last" => %{"status" => status} = last}}},
          lines
        )
        when status != "skipped", do: check_row(last, lines)

    def verification_rows(_entry, _lines), do: []

    defp check_row(%{"status" => status} = last, lines) do
      id = last["task_id"] || last["through_seq"]
      key = if status == "running", do: {:pending, id}, else: id
      row = {:verification, key, verification_text(last)}
      if row in lines, do: [], else: [row]
    end

    defp verification_text(%{"status" => "running", "command" => command}), do: brief(command)

    defp verification_text(last) do
      detail = brief(last["command"] || last["reason"])
      logs = if last["task_id"], do: " · F6 Tasks for logs", else: ""
      "Verification #{verification_status(last)} · #{detail}#{logs}"
    end

    defp verification_status(%{"status" => "failed", "exit_status" => status})
         when status in [126, 127],
         do: "blocked (exit #{status})"

    defp verification_status(%{"status" => "failed", "exit_status" => status})
         when is_integer(status),
         do: "failed (exit #{status})"

    defp verification_status(%{"status" => "denied"}), do: "blocked by permissions"
    defp verification_status(%{"status" => "failed_to_run"}), do: "unavailable"
    defp verification_status(%{"status" => "output_limit"}), do: "stopped at the output limit"
    defp verification_status(%{"status" => status}), do: String.replace(status, "_", " ")

    @doc "Rows for a harness message, or `nil` for a message the person typed."
    @spec harness_lines(entry :: Lemieux.Entry.t()) ::
            [{:hook, String.t()} | {:handoff, :review, String.t()}] | nil
    def harness_lines(%{type: :user, payload: %{"text" => text}} = entry) when is_binary(text) do
      if Transcript.stop_hook?(entry) do
        if String.starts_with?(text, Verify.marker()),
          do: [{:handoff, :review, "Verification follow-up · answer pending"}],
          else: split_lines(:hook, String.replace(text, @hook_tag, ""))
      end
    end

    def harness_lines(_entry), do: nil
  end
end
