defmodule Lemieux.Conversation.Events do
  @moduledoc false

  alias Lemieux.Context
  alias Lemieux.Conversation
  alias Lemieux.Conversation.Accounting
  alias Lemieux.Conversation.Command
  alias Lemieux.Conversation.Messages
  alias Lemieux.Conversation.Shell
  alias Lemieux.Extensions.AgentMemory.Receipt
  alias Lemieux.Feedback.Dialogue

  # The pending notes go ahead of what was typed, oldest first, and are
  # spent: a second message does not carry the first one's `git status` again.
  @doc "Consumes the pending notes once, ahead of the next prompt or steer."
  @spec carrying_context(conversation :: Conversation.t(), line :: String.t()) ::
          {Conversation.t(), String.t()}
  def carrying_context(%Conversation{pending_context: []} = conversation, line),
    do: {conversation, line}

  def carrying_context(%Conversation{pending_context: notes} = conversation, line) do
    text = Enum.join(Enum.reverse(notes) ++ [line], "\n\n")
    {%{conversation | pending_context: []}, text}
  end

  @doc "Reduces one session event to the next conversation and its ordered effects."
  @spec event(conversation :: Conversation.t(), event :: term()) ::
          {Conversation.t(), [Conversation.effect()]}
  def event(conversation, event)

  def event(conversation, {:text_delta, %{text: text}}), do: {conversation, [{:write, text}]}
  def event(conversation, {:text_delta, text}), do: {conversation, [{:write, text}]}
  def event(conversation, {:tool_delta, %{text: text}}), do: {conversation, [{:write, text}]}

  # Route receipts are illustrative comparisons, not transcript lines or
  # billed usage. Keeping them here lets both interactive front ends show one
  # running status without changing Session's spending and budget decisions.
  def event(conversation, {:route_observation, %{"kind" => "ixway_api_equivalent"} = observation}) do
    {Accounting.note_estimate(conversation, observation), []}
  end

  def event(conversation, {:route_observation, _observation}), do: {conversation, []}

  def event(conversation, {:usage, usage}),
    do: {Accounting.record(conversation, usage), []}

  def event(conversation, {:subagent, [_root_id, _child_id], {:usage, usage}})
      when is_map(usage),
      do: {Accounting.record_delegated(conversation, usage), []}

  def event(conversation, {:tool_call, call}),
    do: {conversation, [{:say, "  · #{call.name} #{summarise(call.arguments)}"}]}

  def event(conversation, {:entry, %{type: :extension_state} = entry}) do
    case Receipt.notice(entry) do
      nil -> {conversation, []}
      message -> {conversation, [{:say, message}]}
    end
  end

  def event(conversation, {:entry, %{type: :tool_result, payload: payload}}) do
    marker = if payload["error"] == true, do: "✗", else: "✓"
    name = payload["name"] || "tool"
    output = preview(payload["output"])

    {conversation, [{:say, "  #{marker} #{name} #{output}" |> String.trim_trailing()}]}
  end

  def event(conversation, {:question, question}) do
    normalized = Map.put_new(question, :options, [])

    {%{conversation | asking: normalized.call_id, question: normalized},
     [{:say, format_question(normalized)}, {:asked, question}]}
  end

  # A hook parked this call. The session says so twice — the `:approval`
  # entry it writes, then the `{:tool_approval, call}` event — and a host
  # attached late may hear either first, so both list it and only the first
  # to arrive says anything.
  def event(conversation, {:tool_approval, call}) when is_map(call),
    do: parked(conversation, approval(call))

  def event(
        conversation,
        {:entry, %{type: :approval, payload: %{"kind" => "approval", "status" => "pending"} = p}}
      ),
      do: parked(conversation, approval(p))

  # The decision, whoever made it: this host, another one on the same
  # session, or the timeout. The tool result that follows says what became
  # of the call; this only stops waiting on it.
  def event(
        conversation,
        {:entry,
         %{type: :approval, payload: %{"kind" => "approval", "call_id" => id, "status" => status}}}
      )
      when status in ~w(allowed denied rewritten timed_out),
      do: {forget_approval(conversation, id), []}

  # A question answered from another host, or timed out: the next line typed
  # here is no longer an answer to it.
  def event(
        %Conversation{asking: id} = conversation,
        {:entry,
         %{type: :approval, payload: %{"kind" => "question", "call_id" => id, "status" => status}}}
      )
      when status in ~w(answered timed_out cancelled),
      do: {%{conversation | asking: nil, question: nil}, []}

  # What `Lemieux.Session.resolve_tool/3` said. The entry above clears the
  # call when the answer landed; a call that was not there to answer — taken
  # by another host, or timed out a moment ago — is cleared here and said,
  # because a host that got no error would believe it had approved something
  # it had not.
  def event(conversation, {:approval_result, id, :ok}),
    do: {forget_approval(conversation, id), []}

  def event(conversation, {:approval_result, id, {:error, :unknown_call}}),
    do:
      {forget_approval(conversation, id),
       [{:say, "#{id} is not waiting any more · it was answered elsewhere, or timed out"}]}

  # Kept rather than announced: the status line belongs after the turn's
  # output, next to the prompt, not in the middle of it.
  def event(conversation, {:context, context}) do
    # The durable projection replaces the position, even while a child
    # is still settling. Keep the front end's running usage across it.
    context = %{context | live_usage: conversation.context.live_usage}
    note_unmeasured(%{conversation | context: context})
  end

  # Elixir mode is "the file tools are gone and `elixir` is here", not an exact
  # list. It was an exact list, and then delegation arrived beside `elixir` and
  # turning the mode *on* announced that it was off — a literal list cannot
  # survive the catalog gaining anything.
  def event(conversation, {:tools_changed, _previous, tools}) when is_list(tools) do
    message =
      if Conversation.elixir_mode?(tools),
        do: elixir_mode_message(tools),
        else: "Elixir mode off · tools: #{Enum.join(tools, ", ")}"

    {conversation, [{:say, message}]}
  end

  def event(conversation, {:tool_access_changed, action, names, _local_tools}) do
    {conversation, [{:say, "tools #{action}: #{Enum.join(names, ", ")}"}]}
  end

  def event(conversation, {:tools_status, []}),
    do: {conversation, [{:say, "no tools are currently available"}]}

  def event(conversation, {:tools_status, statuses}) when is_list(statuses) do
    {conversation, [{:say, Enum.map_join(statuses, "\n", &tool_status/1)}]}
  end

  # What the cut cost, what it bought, and what it found. One clause rather than
  # four, because the sections and the token counts are each present or absent
  # independently. The token counts are the point of the line: an entry count
  # measures the transcript, and the reason anybody compacts is the window.
  # The event still carries a byte-apportioned projection for hosts that want
  # it. The interactive report names the last measured request and leaves the
  # next one unknown until provider usage arrives.
  def event(conversation, {:compacted, %{entries: entries} = compacted}) do
    line =
      ["  · summarised the earlier conversation (#{length(entries)} entries)"] ++
        compaction_window(compacted) ++ compaction_sections(compacted)

    usage = Map.get(compacted, :usage)
    conversation = Accounting.after_compaction(conversation, usage)

    {conversation, [{:say, Enum.join(line, " · ")}]}
  end

  # A host may still clear context through Session.clear/1. The session event
  # is the one line that reports it. The count
  # is what stopped being sent, not what was removed — nothing is ever removed.
  def event(conversation, {:cleared, %{entries: entries}}),
    do: {conversation, [{:say, "  · cleared #{entries} entries · still in the transcript"}]}

  # A host clear operation's synchronous half, deliberately silent when it worked: the
  # `{:cleared, …}` event above has already said so, and `/compact` printing both
  # its event and its result is a wart rather than a pattern to copy. Only failures
  # speak here, because no event is emitted for them.
  def event(conversation, {:clear_result, {:ok, _cleared}}),
    do: Conversation.ready_unless_busy(conversation)

  def event(conversation, {:clear_result, {:error, :nothing_to_do}}),
    do: Conversation.ready_unless_busy(conversation, [{:say, "nothing to clear"}])

  def event(conversation, {:clear_result, {:error, reason}}),
    do:
      Conversation.ready_unless_busy(conversation, [
        {:say, "could not clear: #{Messages.describe(reason)}"}
      ])

  # A model change is somebody's choice — the person's `/model` or
  # `/provider`, a provider picked in a first-run panel — so a placeholder
  # the conversation started on stops being one (`Conversation.unchosen/1`).
  def event(conversation, {:model_changed, _old, model}) do
    # The new window may still be in flight. Keep usage totals, but do
    # not show the old model's remaining space under the new model's name.
    context = %{conversation.context | window: nil, planning_window: nil, fraction: nil}

    {%{conversation | model: model, model_chosen?: true, noted_window?: false, context: context},
     [{:say, "switched to #{model}"}]}
  end

  def event(conversation, {:fast_mode_changed, _old, mode}),
    do: {%{conversation | fast_mode: mode}, []}

  def event(conversation, {:priority_changed, old, tier}) do
    effects =
      if tier == nil and old != "standard",
        do: [{:say, "Requested priority is unavailable here · using the connection default"}],
        else: []

    {%{conversation | priority: tier}, effects}
  end

  def event(conversation, {:reasoning_effort_changed, _old, effort}) do
    {%{conversation | reasoning_effort: effort}, [{:say, "reasoning effort: #{effort}"}]}
  end

  def event(conversation, {:mcp_status, []}),
    do: {conversation, [{:say, "no MCP servers configured · /mcp add PATH"}]}

  def event(conversation, {:mcp_status, statuses}) when is_list(statuses) do
    lines =
      Enum.map_join(statuses, "\n", fn status ->
        "#{status.name} · #{status.transport} · #{status.tool_count} tools"
      end)

    {conversation, [{:say, lines}]}
  end

  def event(conversation, {:mcp_result, action, :ok}),
    do: {conversation, [{:say, "MCP #{action} complete"}]}

  def event(conversation, {:mcp_result, _action, {:error, reason}}),
    do: {conversation, [{:say, "MCP: #{Messages.describe(reason)}"}]}

  def event(conversation, {:compaction_failed, reason}),
    do:
      {conversation,
       [{:say, "  · could not summarise the conversation: #{Messages.describe(reason)}"}]}

  # The front end's half of `/reflect`, fed in before the model is asked: a
  # reflection is a turn, so a line typed while it runs is a steer. The parse
  # cannot mark the conversation busy itself, because a host policy may still
  # refuse the command between the parse and the call.
  def event(conversation, {:reflection_started, _mode}),
    do: {%{conversation | busy?: true}, []}

  def event(conversation, {:entry, %{type: :user, payload: %{"source" => "notification"}}}),
    do: {%{conversation | busy?: true}, []}

  def event(
        conversation,
        {:entry,
         %{
           type: :error,
           payload: %{"stop_reason" => reason, "max_turns" => _, "turns_taken" => _} = limit
         }}
      )
      when reason in ["max_turns", "no_progress"],
      do: {conversation, [{:say, loop_stop_message(limit) <> turn_limit_hint(limit)}]}

  def event(conversation, {:reflection_result, :ok}), do: {conversation, []}

  def event(conversation, {:reflection_result, {:error, reason}}),
    do:
      {%{conversation | busy?: false, reflecting: nil},
       [{:say, "Could not reflect: #{inspect(reason)}"}, :ready]}

  # The anchors the front end read from its own session. A session with
  # nothing a person could point at cannot carry anchored feedback, and says
  # so rather than writing a record whose anchor was invented.
  def event(
        %Conversation{feedback: {:pending, text}} = conversation,
        {:feedback_anchors, anchors}
      ) do
    case Dialogue.open(anchors, text: text) do
      {:ok, dialogue} ->
        capture(conversation, {:ask, dialogue})

      {:error, :nothing_to_anchor} ->
        {%{conversation | feedback: nil},
         [{:say, "nothing to anchor feedback to yet — say something first"}, :ready]}
    end
  end

  def event(conversation, {:feedback_anchors, _anchors}), do: {conversation, []}

  def event(conversation, {:bug_report_result, {:ok, report}}),
    do: bug_preview(conversation, report)

  def event(conversation, {:bug_submit_result, {:preview, report}}),
    do: bug_preview(conversation, report)

  def event(conversation, {:bug_submit_result, {:ok, url}}),
    do: {%{conversation | bug_report: nil}, [{:say, "bug report submitted: " <> url}]}

  def event(conversation, {kind, {:error, reason}})
      when kind in [:bug_report_result, :bug_submit_result],
      do:
        {%{conversation | bug_report: report_failed(conversation.bug_report)},
         [{:say, "could not report bug: " <> Messages.describe(reason)}]}

  def event(conversation, {:feedback_result, {:ok, id}}),
    do:
      {conversation, [{:say, "feedback #{id} captured · not part of this conversation"}, :ready]}

  def event(conversation, {:feedback_result, {:error, reason}}),
    do:
      {conversation, [{:say, "could not capture feedback: #{Messages.describe(reason)}"}, :ready]}

  def event(conversation, {:opportunities_result, {:ok, []}}),
    do:
      {conversation,
       [{:say, "  · no opportunities the evidence supports · nothing recorded"}, :ready]}

  def event(conversation, {:opportunities_result, {:ok, ids}}) when is_list(ids) do
    counted = if length(ids) == 1, do: "1 opportunity", else: "#{length(ids)} opportunities"
    lines = ["  · recorded #{counted} as feedback"] ++ Enum.map(ids, &"    #{&1}")

    {conversation, [{:say, Enum.join(lines, "\n")}, :ready]}
  end

  def event(conversation, {:opportunities_result, {:error, reason}}),
    do:
      {conversation,
       [{:say, "could not record opportunities: #{Messages.describe(reason)}"}, :ready]}

  def event(conversation, {:compaction_result, {:ok, %{entries: _entries}}}),
    do: Conversation.ready_unless_busy(conversation)

  def event(conversation, {:compaction_result, {:error, :nothing_to_do}}),
    do: Conversation.ready_unless_busy(conversation, [{:say, "nothing worth summarising yet"}])

  def event(conversation, {:compaction_result, {:error, reason}}),
    do:
      Conversation.ready_unless_busy(conversation, [
        {:say, "could not summarise: #{Messages.describe(reason)}"}
      ])

  # The synchronous half of `/refresh`, handed back by the front end. Nothing
  # to say when nothing moved: the answer to "are these still current?" being
  # yes is the quiet case, and a turn does not start.
  def event(conversation, {:refresh_result, {:ok, 0}}),
    do: Conversation.ready_unless_busy(conversation, [{:say, "every attached file is current"}])

  def event(conversation, {:refresh_result, {:ok, count}}),
    do: {conversation, [{:say, "re-attached #{count} changed #{Messages.plural(count, "file")}"}]}

  def event(conversation, {:refresh_result, {:error, reason}}),
    do:
      Conversation.ready_unless_busy(conversation, [
        {:say, "could not refresh: #{Messages.describe(reason)}"}
      ])

  # A provider failure, worded by what the person can do about it. `/retry`
  # is offered only where sending the same request again could work: it
  # cannot fix a key, refill an account or shrink a conversation, and a hint
  # that says otherwise sends somebody round the same failure twice.
  def event(conversation, {:error, reason}),
    do: {conversation, [{:say, Messages.error_line(conversation, reason)}]}

  # The session is trying again on its own; the person should see that the
  # wait is deliberate and how long it is, not a screen that went quiet. A
  # retry after the answer had started says so, because the partial answer
  # stays on the screen and in the transcript, and the next one starts over.
  def event(
        conversation,
        {:provider_retry, %{attempt: attempt, max: max, delay_ms: delay} = retry}
      ) do
    kept = if Map.get(retry, :after_output) == true, do: " · the partial answer is kept", else: ""

    {conversation,
     [
       {:say,
        "#{Messages.retry_description(conversation, retry)} · " <>
          "retrying in #{Messages.retry_delay(delay)} (#{attempt}/#{max})" <> kept}
     ]}
  end

  # Said once per model, and it replaces the older note below: the session
  # now plans with a conservative window rather than none, so the sentence to
  # read is how big that window was assumed to be and how to say the real one.
  # A host that turned the fallback off (`context_window_fallback: nil`) gets
  # the other true sentence: nothing compacts on a threshold it cannot place.
  def event(conversation, {:context_window_unknown, %{} = unknown}) do
    model = Map.get(unknown, :model) || conversation.model
    fallback = Map.get(unknown, :fallback)

    assumed =
      if is_integer(fallback),
        do: "is planning as if it held #{Accounting.tokens(fallback)} tokens",
        else: "will not compact on its own"

    {%{conversation | noted_window?: true}, [{:say, unknown_window(model, assumed)}]}
  end

  # Said once per model and window. A window this small loses the task, and a
  # local server loses it without an error: Ollama drops the oldest part of a
  # conversation that does not fit. Its window is the server's setting, which
  # nothing a request carries can change, so that is the fix named.
  def event(
        conversation,
        {:context_window_small, %{model: _model, window: _window, overhead: _overhead} = small}
      ),
      do: {conversation, [{:say, "  · " <> small_window(small)}]}

  # The session summarised and the next request was still over the threshold,
  # so it stopped summarising on its own for a while rather than paying for a
  # summary every few requests. Saying so is what keeps that from looking
  # like a session that forgot how to compact.
  def event(
        conversation,
        {:compaction_ineffective,
         %{input_tokens: _tokens, threshold: _threshold, retry_in: _retry_in} = ineffective}
      ),
      do:
        {conversation,
         [{:say, "  · " <> ineffective_compaction(ineffective) <> " · /compact still works"}]}

  # A person's own command, back from the session's environment: shown the
  # way a terminal would have shown it, and held for their next message.
  def event(conversation, {:shell_result, _command, {:ok, result}}) do
    conversation
    |> Conversation.note_for_next(Shell.context(result))
    |> Conversation.ready_unless_busy([
      {:say, Shell.display(result)},
      {:say, "  · shared with your next message"}
    ])
  end

  def event(conversation, {:shell_result, _command, {:error, message}}),
    do: Conversation.ready_unless_busy(conversation, [{:say, Messages.describe(message)}])

  def event(conversation, {:diff_result, {:ok, text}}),
    do: Conversation.ready_unless_busy(conversation, [{:say, text}])

  def event(conversation, {:diff_result, {:error, message}}),
    do: Conversation.ready_unless_busy(conversation, [{:say, Messages.describe(message)}])

  def event(conversation, {:export_result, {:ok, path}}),
    do:
      Conversation.ready_unless_busy(conversation, [
        {:say, "exported this conversation to #{path}"}
      ])

  def event(conversation, {:export_result, {:error, reason}}),
    do:
      Conversation.ready_unless_busy(conversation, [
        {:say, "could not export: #{Messages.describe(reason)}"}
      ])

  def event(
        %{usage_request_id: id} = conversation,
        {:account_usage_result, id, {:ok, report, text}}
      ),
      do: {%{conversation | account_usage: report, usage_request_id: nil}, [{:say, text}]}

  def event(
        %{usage_request_id: id} = conversation,
        {:account_usage_result, id, {:error, message}}
      ),
      do: {%{conversation | usage_request_id: nil}, [{:say, message}]}

  def event(conversation, {:account_usage_result, _stale_id, _result}), do: {conversation, []}

  def event(conversation, {:extension_result, report}) when is_binary(report),
    do: Conversation.ready_unless_busy(conversation, [{:say, report}])

  def event(conversation, {:doctor_result, report}) when is_binary(report),
    do: Conversation.ready_unless_busy(conversation, [{:say, report}])

  # What undo put back is said to the person and noted for the model: the
  # model's context still describes the edits, and a model not told they are
  # gone reasons from files that no longer exist.
  def event(conversation, {:undo_result, {:ok, report}}),
    do: undone(conversation, [report])

  def event(conversation, {:rewind_result, {:ok, reports}}) when is_list(reports),
    do: undone(conversation, reports)

  # "nothing to undo · only file changes the agent made in this session are
  # kept" used to answer here even after a command deleted a file outside a
  # git repository; it read as "the agent changed nothing". A turn that did
  # something undo cannot reverse comes back as a report that says so, which
  # leaves this for when no recorded turn is left.
  def event(conversation, {kind, {:error, :nothing_to_undo}})
      when kind in [:undo_result, :rewind_result],
      do: Conversation.ready_unless_busy(conversation, [{:say, Command.Undo.nothing()}])

  def event(conversation, {kind, {:error, {:unwritable, path}}})
      when kind in [:undo_result, :rewind_result] and is_binary(path),
      do: Conversation.ready_unless_busy(conversation, [{:say, Command.Undo.unwritable(path)}])

  def event(conversation, {kind, {:error, :still_recording}})
      when kind in [:undo_result, :rewind_result],
      do: Conversation.ready_unless_busy(conversation, [{:say, Command.Undo.still_recording()}])

  # `/redo` answers through `:undo_result` — see `Lemieux.Conversation.Command.Redo`.
  def event(conversation, {:undo_result, {:error, :nothing_to_redo}}),
    do: Conversation.ready_unless_busy(conversation, [{:say, Command.Redo.nothing()}])

  def event(conversation, {kind, {:error, reason}}) when kind in [:undo_result, :rewind_result],
    do:
      Conversation.ready_unless_busy(conversation, [
        {:say, "could not undo: #{Messages.describe(reason)}"}
      ])

  def event(conversation, {:mcp_prompts_result, {:ok, prompts}}) when is_list(prompts),
    do: Conversation.ready_unless_busy(conversation, [{:say, Command.Prompts.describe(prompts)}])

  def event(conversation, {:mcp_prompts_result, {:error, reason}}),
    do:
      Conversation.ready_unless_busy(conversation, [
        {:say, "could not list MCP prompts: #{Messages.describe(reason)}"}
      ])

  def event(conversation, {:mcp_prompt_result, command, {:ok, text}}),
    do: send_prompt(conversation, text, "sending /#{command}")

  def event(conversation, {:mcp_prompt_result, command, {:error, reason}}),
    do:
      Conversation.ready_unless_busy(conversation, [
        {:say, "/#{command}: #{Messages.describe(reason)}"}
      ])

  # A command's answer that is only a line — `/verify`, whose check had to
  # read the session off the host's draw loop.
  def event(conversation, {:said, text}) when is_binary(text),
    do: Conversation.ready_unless_busy(conversation, [{:say, text}])

  # Remembered for later sessions, which read the file at start, and told to
  # this one now: "remember we use tabs" should not wait for a restart.
  def event(conversation, {:memory_saved, path, text}) do
    conversation
    |> Conversation.note_for_next("[The person asked you to remember this from now on: #{text}]")
    |> Conversation.ready_unless_busy([
      {:say, "remembered in #{path} · later sessions read it at start"}
    ])
  end

  # A prompt a command wrote rather than the person: `/init`. Busy is set
  # here, when it is sent, rather than in the parse — a host policy may still
  # refuse the command after the parse, and a conversation left busy by a
  # refused command would treat every later line as a steer.
  def event(conversation, {:send_prompt, text, note}) when is_binary(text),
    do: send_prompt(conversation, text, note)

  def event(conversation, {:retry_result, :ok}), do: {%{conversation | busy?: true}, []}

  def event(conversation, {:retry_result, {:error, :busy}}),
    do: {conversation, [{:say, "it is still running"}]}

  def event(conversation, {:retry_result, {:error, :nothing_to_retry}}),
    do: {conversation, [{:say, "nothing failed, so there is nothing to retry"}]}

  def event(conversation, {:retry_result, {:error, reason}}),
    do: {conversation, [{:say, "could not retry: #{Messages.describe(reason)}"}]}

  def event(conversation, {:finished, :cancelled}),
    do: finished(conversation, [{:say, "cancelled"}], :cancelled)

  def event(conversation, {:finished, {:budget, %{spent: spent, estimate: estimate, cap: cap}}}),
    do:
      finished(
        conversation,
        [
          {:say,
           "stopped before the next request: #{money(spent)} spent + #{money(estimate)} estimated, " <>
             "cap #{money(cap)}"}
        ],
        :budget
      )

  def event(conversation, {:finished, stop_reason}), do: finished(conversation, [], stop_reason)

  def event(conversation, _other), do: {conversation, []}

  @doc "Formats the progress guard or turn limit with the recorded counts."
  @spec loop_stop_message(limit :: map()) :: String.t()
  def loop_stop_message(%{
        "stop_reason" => "no_progress",
        "reason" => reason,
        "turns_taken" => used,
        "max_turns" => max
      }),
      do: "Progress guard stopped the turn (#{used}/#{max} model requests) · #{reason}"

  def loop_stop_message(%{"turns_taken" => used, "max_turns" => max} = limit) do
    message = "Turn limit reached (#{used}/#{max} model requests)."
    if limit["follow_up_saved"], do: message <> " Follow-up results are saved.", else: message
  end

  @doc "Suggests how to continue when a turn exhausts its allowance."
  @spec turn_limit_hint(limit :: map()) :: String.t()
  def turn_limit_hint(%{"stop_reason" => "no_progress"}), do: ""

  def turn_limit_hint(%{}) do
    " Send a new prompt for a fresh allowance, or reopen this session with --max-turns N."
  end

  defp compaction_window(%{tokens: %{before: before, after: _remaining}}),
    do: ["last request #{Accounting.tokens(before)} tok"]

  defp compaction_window(_compacted), do: []

  # What is still open and what has not been checked are the two numbers a
  # person reads a structured compaction for.
  defp compaction_sections(%{sections: %{} = sections}) do
    [
      "open #{length(sections.open_work)}",
      "blocked #{length(sections.dependencies)}",
      "decided #{length(sections.decisions)}",
      "unverified #{length(sections.verification_debt)}"
    ]
  end

  defp compaction_sections(_compacted), do: []

  defp elixir_mode_message(tools) do
    case tools -- ["elixir"] do
      [] -> "Elixir mode on · only the elixir tool is available"
      rest -> "Elixir mode on · the file tools are off · also: #{Enum.join(rest, ", ")}"
    end
  end

  # A reflection that asked for opportunities has a second half: the answer is a
  # JSON list that belongs in the feedback ledger, and the turn ending is the
  # only moment at which it exists. Mining is emitted before `:ready` so the
  # prompt comes back after the records are written rather than mid-write.
  defp finished(%Conversation{reflecting: :opportunities} = conversation, said, stop_reason) do
    {%{conversation | busy?: false, asking: nil, question: nil, approvals: [], reflecting: nil},
     said ++
       announce(conversation.context) ++
       truncated(stop_reason) ++ [:mine_opportunities, :idle]}
  end

  defp finished(conversation, said, stop_reason) do
    {asking, question} =
      if match?(%{deferred: true}, conversation.question),
        do: {conversation.asking, conversation.question},
        else: {nil, nil}

    {%{
       conversation
       | busy?: false,
         asking: asking,
         question: question,
         approvals: [],
         reflecting: nil
     }, said ++ cut_off(stop_reason) ++ announce(conversation.context) ++ [:ready, :idle]}
  end

  # A turn the output cap ended stops mid-answer, and it used to stop without
  # a word: a long file write, or a local model repeating itself up to the
  # 16,384-token cap a direct Ollama request now carries, just ended, and
  # looked finished. The cap is the model's or the provider's, which nothing
  # typed here raises; what a person can do is ask for the rest.
  # `Lemieux.Extensions.Continuation` asks for it on its own; this is what is
  # left when the answer was cut off again with nothing done in between.
  defp cut_off(:length),
    do: [
      {:say,
       "  · the answer was cut off at the model's output limit · " <>
         "send \"continue\" to have it pick up where it stopped"}
    ]

  defp cut_off(_stop_reason), do: []

  # Only the last report of a rewind may say which turn another /undo would
  # take, or offer --force: the ones before it name a turn the next report
  # has already undone, and --force finishes only the last undo.
  defp undone(conversation, []),
    do: Conversation.ready_unless_busy(conversation, [{:say, Command.Undo.nothing()}])

  defp undone(conversation, reports) do
    {earlier, [last]} = Enum.split(reports, -1)

    said =
      earlier
      |> Enum.map(&Map.merge(&1, %{next: nil, last?: false}))
      |> Kernel.++([last])
      |> Enum.map(&{:say, Command.Undo.describe(&1)})

    conversation =
      case Command.Undo.note(reports) do
        nil -> conversation
        note -> Conversation.note_for_next(conversation, note)
      end

    Conversation.ready_unless_busy(conversation, said)
  end

  # Mid-turn it is a steer, said as one: a second prompt cannot start under a
  # running turn, and dropping what the command produced would lose it.
  defp send_prompt(%Conversation{busy?: true} = conversation, text, _note),
    do: {conversation, [{:say, "a turn is running, so this goes in as a steer"}, {:steer, text}]}

  defp send_prompt(conversation, text, note) do
    {conversation, text} = carrying_context(conversation, text)
    {%{conversation | busy?: true}, [{:say, note}, {:prompt, text}]}
  end

  # A reflection that ran out of output tokens produces a half-written JSON array,
  # which parses to nothing and reads as "the evidence supported no opportunities".
  # Two live GLM runs at the default output limit did exactly that.
  defp truncated(:length),
    do: [
      {:say,
       "  · the reflection ran out of output tokens, so anything after the cut is lost · " <>
         "raise the model's max tokens and try again"}
    ]

  defp truncated(_stop_reason), do: []

  @doc "Renders a question with its fields, options and instructions for answering."
  @spec format_question(payload :: map()) :: String.t()
  def format_question(%{question: question} = payload) do
    options = Map.get(payload, :options, [])
    fields = Map.get(payload, :fields) || []

    head =
      case Map.get(payload, :title) do
        title when is_binary(title) and title != "" -> "? #{title} — #{question}"
        _none -> "? #{question}"
      end

    head =
      case Map.get(payload, :diagram) do
        diagram when is_binary(diagram) -> head <> "\n" <> diagram
        _missing -> head
      end

    head = Enum.reduce(fields, head, fn field, text -> text <> "\n  " <> field_line(field) end)

    head = if payload[:instructions], do: head <> "\n" <> payload.instructions, else: head
    head = head <> question_answer_hint(payload)

    Enum.reduce(Enum.with_index(options, 1), head, &format_question_option/2)
  end

  defp question_answer_hint(%{type: "multi_select"}),
    do: "\nSelect numbers separated by commas, /none, or type your own answer."

  defp question_answer_hint(%{type: "ranking"}),
    do: "\nType every option number in priority order, separated by commas."

  defp question_answer_hint(%{type: "number"}), do: "\nType a number."
  defp question_answer_hint(%{type: "text"}), do: "\nType your answer."
  defp question_answer_hint(_payload), do: ""

  defp format_question_option({option, index}, text) do
    label = value(option, :label) || ""
    description = value(option, :description)
    detail = if is_binary(description), do: " — #{description}", else: ""
    preview = value(option, :preview)
    suffix = if is_binary(preview), do: "\n     " <> preview, else: ""
    diagram = value(option, :diagram)
    suffix = if is_binary(diagram), do: suffix <> "\n" <> diagram, else: suffix
    text <> "\n  #{index}. #{label}#{detail}" <> suffix
  end

  # One requested field of an elicitation: what it is called, what type the
  # answer is cast to, and what the server said it is for.
  @doc false
  @spec field_line(field :: term()) :: String.t()
  def field_line(field) when is_map(field) do
    name = value(field, :name) || "?"
    type = value(field, :type) || "string"
    line = "#{name} · #{type}"

    case value(field, :description) do
      description when is_binary(description) and description != "" ->
        line <> " — " <> description

      _none ->
        line
    end
  end

  def field_line(_field), do: "?"

  defp parked(conversation, %{call_id: call_id} = approval) do
    if Enum.any?(conversation.approvals, &(&1.call_id == call_id)) do
      {conversation, []}
    else
      approvals = conversation.approvals ++ [approval]

      {%{conversation | approvals: approvals},
       [{:say, approval_card(approval, length(approvals))}, {:approval, approval}]}
    end
  end

  # What a person reads before deciding: the tool, enough of its arguments to
  # know what it would do, and the two answers. When it is not the only call
  # waiting, the count, because a bare `y` answers the oldest and the
  # commands are how to name another.
  defp approval_card(%{name: name, arguments: arguments}, waiting) do
    target = String.trim("#{name} #{summarise(arguments)}")
    card = "? approve #{target}? · y runs it · n [reason] refuses it"

    if waiting > 1,
      do: card <> " · #{waiting} waiting · /approve ID or /deny ID picks one",
      else: card
  end

  defp forget_approval(conversation, call_id),
    do: %{conversation | approvals: Enum.reject(conversation.approvals, &(&1.call_id == call_id))}

  # The parked call as the session's event carries it (`%{id:, name:,
  # arguments:}`, the hook's own map) or as its `:approval` entry recorded it
  # (`"call_id"` and a `"detail"` with the name and arguments), in one shape.
  defp approval(%{"call_id" => call_id, "detail" => detail}) when is_map(detail) do
    %{
      call_id: call_id,
      name: detail["name"] || "tool",
      arguments: detail["arguments"] || %{}
    }
  end

  defp approval(call) when is_map(call) do
    %{
      call_id: value(call, :id) || value(call, :call_id) || "tool",
      name: value(call, :name) || "tool",
      arguments: value(call, :arguments) || %{}
    }
  end

  defp value(map, key) when is_atom(key),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp money(nil), do: "unknown"
  defp money(amount), do: "$#{amount}"

  # Only once the window is half gone. A session that will never fill one
  # should not have a token count printed under every answer it gives, and a
  # session that is about to fill one should not have to be asked.
  defp announce(%Context{fraction: fraction} = context) when is_float(fraction) do
    if fraction >= 0.5, do: [{:say, "  " <> Accounting.status(context)}], else: []
  end

  defp announce(_context), do: []

  # Said once, and only for a session that never said it itself. The session's
  # own `{:context_window_unknown, _}` comes before its first request and is
  # the accurate one: it knows whether a fallback window is being planned
  # against. This used to say the session "will not compact on its own",
  # which stopped being true when the fallback arrived — the sentence a
  # person saw while their local model compacted at a third of its window.
  defp note_unmeasured(%Conversation{noted_window?: true} = conversation), do: {conversation, []}

  defp note_unmeasured(%Conversation{context: %Context{window: nil}} = conversation),
    do: {%{conversation | noted_window?: true}, [{:say, unmeasured(conversation.model)}]}

  defp note_unmeasured(conversation), do: {%{conversation | noted_window?: true}, []}

  # A local Ollama model's window is the daemon's to say, and the session
  # learns it from the daemon once the model has loaded; a flag here would
  # only describe it, so the flag is not the advice.
  defp unknown_window("ollama:" <> _tag = model, assumed),
    do:
      "  · Ollama has not said yet what window it serves #{model} with, so this " <>
        "session #{assumed} until it does · `ollama ps` shows it once the model is loaded"

  defp unknown_window(model, assumed),
    do:
      "  · nothing publishes #{model}'s context window, so this session #{assumed} · " <>
        "pass --context-window N if you know it"

  defp unmeasured("ollama:" <> _tag = model),
    do:
      "  · Ollama has not said what window it serves #{model} with · " <>
        "`ollama ps` shows it once the model is loaded"

  defp unmeasured(model),
    do: "  · nothing publishes #{model}'s context window · pass --context-window N if you know it"

  @doc "Explains why a context window is too small and where to enlarge it."
  @spec small_window(small :: map()) :: String.t()
  def small_window(%{model: model, window: window, overhead: overhead} = small) do
    "#{model} has a #{thousands(window)}-token context window, and this session's own " <>
      "instructions and tools take about #{thousands(overhead)} of it, which leaves " <>
      "little room to work · " <> small_window_fix(model, small)
  end

  @doc "Reports the request size and the delay before another compaction attempt."
  @spec ineffective_compaction(info :: map()) :: String.t()
  def ineffective_compaction(%{input_tokens: tokens, threshold: threshold, retry_in: retry_in}) do
    "summarising made no room: the next request is still about #{thousands(tokens)} tokens, " <>
      "over the #{thousands(threshold)} this session compacts at, so it will not summarise " <>
      "on its own for #{retry_in} requests"
  end

  # The app's setting as well as the variable: Ollama run as the desktop app
  # does not see a variable exported in a shell.
  defp small_window_fix("ollama:" <> _tag, _small),
    do:
      "Ollama drops what does not fit without saying so: set " <>
        "OLLAMA_CONTEXT_LENGTH=65536 (32768 at the least), or the Ollama app's " <>
        "Context length setting, then restart Ollama and check the CONTEXT column " <>
        "of `ollama ps`"

  defp small_window_fix(_model, %{source: :configured}),
    do: "if the model holds more, pass the real size with --context-window N"

  defp small_window_fix(_model, _small), do: "choose a model with a larger window"

  defp thousands(count) when is_integer(count) do
    count
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp thousands(count), do: to_string(count)

  # The dialogue decides; this only turns its answer into effects. A completed
  # capture clears the field before the write is asked for, so a front end
  # that fails to write cannot leave a dialogue half-open waiting on lines
  # nobody is going to type.
  defp bug_preview(conversation, report) do
    {%{conversation | bug_report: Map.put(report, :phase, :reviewed)},
     [
       {:say, "Sanitized bug report preview (nothing submitted):\n\n" <> report.body},
       {:say,
        "Draft: #{report.path}\nReview/edit that file. /feedback bug submit explicitly submits the reviewed bytes to houllette/lemieux. Changes require another preview before submission. Keep the file to export without GitHub authentication."}
     ]}
  end

  defp report_failed(%{phase: :submitting} = report), do: %{report | phase: :reviewed}
  defp report_failed(_report), do: nil

  @doc "Turns a feedback dialogue step into prompts or a completed submission."
  @spec capture(
          conversation :: Conversation.t(),
          step ::
            {:ask, Dialogue.t()}
            | {:retry, Dialogue.t(), String.t()}
            | {:done, Dialogue.submission()}
        ) :: {Conversation.t(), [Conversation.effect()]}
  def capture(conversation, {:ask, dialogue}),
    do: {%{conversation | feedback: dialogue}, [{:say, Dialogue.question(dialogue)}, :ready]}

  def capture(conversation, {:retry, dialogue, message}),
    do:
      {%{conversation | feedback: dialogue},
       [{:say, message}, {:say, Dialogue.question(dialogue)}, :ready]}

  def capture(conversation, {:done, submission}),
    do: {%{conversation | feedback: nil}, [{:feedback, submission}]}

  defp summarise(arguments) when is_map(arguments) and map_size(arguments) > 0 do
    arguments
    |> Map.values()
    |> Enum.find(&is_binary/1)
    |> case do
      nil -> ""
      value -> value |> String.split("\n", parts: 2) |> List.first() |> String.slice(0, 90)
    end
  end

  defp summarise(_arguments), do: ""

  defp preview(output) when is_binary(output) do
    case String.split(output, "\n", parts: 2) do
      [line] -> String.slice(line, 0, 160)
      [line, _rest] -> String.slice(line, 0, 160) <> " …"
    end
  end

  defp preview(_output), do: ""

  defp tool_status(%{name: name, source: source, enabled?: enabled?}) do
    state = if enabled?, do: "enabled", else: "disabled"
    "#{name} · #{tool_source(source)} · #{state}"
  end

  defp tool_source(:local), do: "local"
  defp tool_source({:mcp, server}), do: "MCP #{server}"
end
