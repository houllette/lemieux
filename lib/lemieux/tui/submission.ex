# What happens to a line once Enter sends it: a skill expanded, the line echoed
# as whatever it turned out to be, a steer held until it is sent, and the
# staged queue sent behind it when the turn ends.
if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Submission do
    @moduledoc "Sends what was typed into a `Lemieux.TUI` to its conversation and session."

    alias Lemieux.Conversation
    alias Lemieux.Conversation.Command
    alias Lemieux.Conversation.Command.Unsteer
    alias Lemieux.Extensions.Workspace.Skill
    alias Lemieux.Session
    alias Lemieux.TUI
    alias Lemieux.TUI.ApprovalReview
    alias Lemieux.TUI.Choices
    alias Lemieux.TUI.CommandPreview
    alias Lemieux.TUI.CompletionSources
    alias Lemieux.TUI.Composer
    alias Lemieux.TUI.Editor
    alias Lemieux.TUI.Effects
    alias Lemieux.TUI.Events
    alias Lemieux.TUI.Flash
    alias Lemieux.TUI.History
    alias Lemieux.TUI.Lifecycle
    alias Lemieux.TUI.Pastes
    alias Lemieux.TUI.Policy
    alias Lemieux.TUI.SkillLoading
    alias Lemieux.TUI.TeamLaunch
    alias Lemieux.TUI.ToolText
    alias Lemieux.TUI.Transcript

    @typep reply :: {:noreply, TUI.t()} | {:stop, TUI.t()}

    @doc false
    @spec submit(TUI.t()) :: reply()
    def submit(state), do: Pastes.dispatch(state, &sending/2)

    # The session exited under the screen. Enter on an empty line brings it
    # back from its transcript; `/new`, `/resume` and `/quit` still work;
    # anything else would be a call to a process that is gone, so it stays in
    # the box until the session is back.
    defp sending("", %TUI{resume: %{down: down}} = state) when not is_nil(down),
      do: {:noreply, Lifecycle.resume_session(state, state.id)}

    defp sending(typed, %TUI{resume: %{down: down}} = state) when not is_nil(down) do
      if String.trim(typed) in ["/quit", "/exit", "/new", "/help"] or
           String.starts_with?(String.trim(typed), "/resume"),
         do: send_input(typed, state),
         else:
           {:noreply,
            Flash.show(state, "the session stopped · Enter on an empty line resumes it")}
    end

    defp sending("", %{conversation: %{feedback: %Lemieux.Feedback.Dialogue{}}} = state),
      do: send_input("", state)

    defp sending("", %{history: %{queue_failed?: true}, conversation: %{busy?: false}} = state),
      do: continue_queued(%{state | history: Map.delete(state.history, :queue_failed?)})

    defp sending("", state), do: {:noreply, state}

    # `a`, `a2`, `always` on a waiting approval card take one of the
    # permission extension's suggestions. See `Lemieux.TUI.Policy`.
    defp sending(typed, %TUI{conversation: %{approvals: [_ | _]}} = state) do
      case Policy.always(typed) do
        {:ok, index} ->
          :ok = ExRatatui.textarea_set_value(state.input, "")
          {:noreply, Policy.take(Pastes.clear(state), index)}

        :error ->
          sending_ordinary(typed, state)
      end
    end

    defp sending(typed, state), do: sending_ordinary(typed, state)

    defp sending_ordinary(typed, %TUI{references: %{skill_load: load}} = state)
         when not is_nil(load) do
      if String.trim(typed) in ["/quit", "/exit", "/new"] or
           String.starts_with?(String.trim(typed), "/resume"),
         do: send_input(typed, SkillLoading.cancel(state)),
         else: {:noreply, Flash.show(state, "loading skill · wait before sending another prompt")}
    end

    defp sending_ordinary(typed, %{conversation: %{busy?: true}} = state) do
      if state.tools.pending_steer && not String.starts_with?(String.trim_leading(typed), "/"),
        do:
          {:noreply, Flash.show(state, "one steer is already waiting · /unsteer takes it back")},
        else: send_input(typed, state)
    end

    defp sending_ordinary(_typed, %{history: %{dispatch: %{}}} = state),
      do: {:noreply, Flash.show(state, "waiting for the session to accept the prompt")}

    defp sending_ordinary(typed, state), do: send_input(typed, state)

    defp send_input(typed, state, parsed \\ nil)

    defp send_input(typed, state, parsed) do
      {conversation, effects} = parsed || conversation_input(state, typed)
      effects = command_effects(state.conversation, typed, effects)
      notes = state.conversation.pending_context -- conversation.pending_context

      cond do
        ApprovalReview.stale?(state, typed) ->
          :ok = Editor.replace(state.input, "")

          {:noreply,
           state
           |> Composer.edited()
           |> Flash.show("That call is no longer waiting. No decision sent.")}

        ApprovalReview.bulk?(effects, typed) ->
          {:noreply, state |> record_input(conversation, typed) |> ApprovalReview.open(effects)}

        preview = CommandPreview.detect(state, typed, effects) ->
          {:noreply,
           state |> record_input(state.conversation, typed) |> CommandPreview.open(preview)}

        :update in effects and state.history.draft not in [nil, ""] ->
          {:noreply, Flash.show(state, "Save or clear your history draft before /update.")}

        steer = Enum.find(effects, &match?({:steer, _text}, &1)) ->
          {:steer, text} = steer
          queue_steer(state, conversation, typed, text)

        true ->
          state
          |> record_input(conversation, typed)
          |> echo_input(typed, effects)
          |> Effects.run(effects, {:direct, Pastes.authored(typed), notes})
      end
    end

    defp queue_steer(state, conversation, typed, text) do
      case enqueue_steer(state.session, text) do
        {:ok, id} ->
          state = record_input(state, conversation, typed)
          {:noreply, put_in(state.tools.pending_steer, %{id: id, text: typed})}

        {:error, :idle} ->
          {:noreply, Flash.show(state, "turn ended · Enter sends your draft as a new prompt")}

        {:error, :not_running} ->
          {:noreply, Flash.show(state, "session stopped before the steer was queued")}
      end
    end

    defp enqueue_steer(session, text) do
      Session.steer(session, text, :while_running)
    catch
      :exit, _gone -> {:error, :not_running}
    end

    defp record_input(state, conversation, typed) do
      :ok = ExRatatui.textarea_set_value(state.input, "")
      state = state |> Pastes.clear() |> ApprovalReview.track("")

      %{
        state
        | conversation: conversation,
          selection: nil,
          command_menu?: true,
          command_index: 0,
          model_tab: "Automatic",
          command_tab: "Quick",
          history: state.history |> History.record(typed) |> History.browsing(nil)
      }
    end

    defp conversation_input(state, typed) do
      case invoked_skill(state, typed) do
        {:ok, _skill, _arguments} when state.conversation.busy? ->
          {state.conversation, [{:say, "wait for the current turn before invoking a skill"}]}

        {:ok, skill, arguments} ->
          {state.conversation, [{:load_skill, skill, arguments}]}

        :error ->
          {conversation, effects} = Conversation.input(state.conversation, typed)
          authored = Pastes.authored(typed)
          trimmed = String.trim(typed)

          effects =
            Enum.map(effects, fn
              {kind, text} when kind in [:prompt, :steer] and trimmed != authored ->
                {kind, String.replace_suffix(text, trimmed, authored)}

              effect ->
                effect
            end)

          {conversation, effects}
      end
    end

    defp invoked_skill(state, "/" <> command) do
      case String.split(command, ~r/\s+/, parts: 2, trim: true) do
        [name | arguments] ->
          find_invoked_skill(state, name, List.first(arguments) || "")

        [] ->
          :error
      end
    end

    defp invoked_skill(_state, _typed), do: :error

    defp find_invoked_skill(state, name, arguments) do
      if MapSet.member?(CompletionSources.reserved_names(state.conversation), name) do
        :error
      else
        case Enum.find(state.skills, &(Skill.qualified_name(&1) == name)) do
          nil -> :error
          skill -> {:ok, skill, arguments}
        end
      end
    end

    defp echo_input(state, "", _effects), do: state

    defp echo_input(%{resume: %{team_setup: %{}}} = state, typed, [{:team, action, _}] = effects)
         when action in [:status, :mode] do
      if TeamLaunch.ordinary?(state), do: state, else: echo_chat_input(state, typed, effects)
    end

    defp echo_input(state, typed, effects) do
      if Enum.any?(effects, &local_result?/1),
        do: state,
        else: echo_chat_input(state, typed, effects)
    end

    defp echo_chat_input(state, typed, effects) do
      cond do
        :diff in effects and
            Conversation.command_decision(Choices.command_policy(state), :diff) == :allow ->
          state

        :compact in effects and
            Conversation.command_decision(Choices.command_policy(state), :compact) == :allow ->
          Events.start_compact_display(state)

        answer = Enum.find(effects, &match?({:answer, _call_id, _answer}, &1)) ->
          {:answer, call_id, value} = answer
          Transcript.append_rows(state, ToolText.answer_rows(call_id, value))

        true ->
          Transcript.say(state, :you, typed)
      end
    end

    # An inspector, a wizard or a short labeled answer already identifies
    # the command. Keep the source for prompt-producing actions and skills.
    defp local_result?(action)
         when action in [
                :help,
                :feedback,
                :context_status,
                :doctor,
                :extension_status,
                :verify_status,
                :permissions_status,
                :model_status,
                :provider_status,
                :reasoning_effort_status,
                :name_status,
                :theme_status,
                :colour_status,
                :priority_status,
                :resume_status,
                :tools_status,
                :mcp_status,
                :mcp_prompts,
                :browser_settings
              ],
         do: true

    defp local_result?({:command_reply, _, _}), do: true
    defp local_result?({:account_usage, _, _}), do: true
    defp local_result?({:extension_command, _, _, _}), do: true
    defp local_result?({:review, "report"}), do: true
    defp local_result?({:bug_report, _, _}), do: true
    defp local_result?({:bug_submit, _}), do: true
    defp local_result?({:rewind, _, false}), do: true
    defp local_result?({action, false}) when action in [:undo, :redo], do: true

    defp local_result?({action, _names})
         when action in [
                :help,
                :set_name,
                :set_theme,
                :set_colour,
                :resume_list,
                :enable_tools,
                :disable_tools,
                :mcp_add,
                :mcp_remove,
                :mcp_reconnect
              ],
         do: true

    defp local_result?(_effect), do: false

    # Conversation stays the shared pure parser available to hosts. These
    # commands normally become already-rendered `:say` effects; the
    # TUI keeps their parsed action until dispatch so its host policy can both
    # filter their contents and deny a command typed by hand.
    defp command_effects(%{asking: id, question: %{questionnaire: true}}, _, effects)
         when is_binary(id), do: effects

    defp command_effects(%{feedback: %Lemieux.Feedback.Dialogue{}}, _, effects), do: effects

    defp command_effects(conversation, typed, [{:say, text} | rest] = effects) do
      case String.split(String.trim(typed), ~r/\s+/, parts: 2) do
        ["/" <> name | args] ->
          module = Command.find(conversation.commands, name)
          [local_reply(module, args, conversation, text) | rest]

        _ ->
          effects
      end
    end

    defp command_effects(_, _, effects), do: effects

    defp local_reply(Command.Help, args, _, _), do: {:help, List.first(args, "")}
    defp local_reply(Command.Context, [], _, _), do: :context_status
    defp local_reply(Command.Rewind, [], %{busy?: false}, _), do: {:rewind, 1, false}

    defp local_reply(Command.Usage, [], %{usage_request_id: nil, account_usage: cached}, _)
         when is_map(cached), do: {:account_usage, nil, cached}

    defp local_reply(module, _, _, text) do
      if module in Command.Builtin.all() or module in Command.Builtin.elixir(),
        do: {:command_reply, "/" <> Command.spec!(module).name, text},
        else: {:say, text}
    end

    # A request already in the mailbox may predate the steer. The request
    # snapshot identifies the exact entries the parent was given.
    @doc false
    @spec deliver_steer(TUI.t(), map()) :: TUI.t()
    def deliver_steer(%{tools: %{pending_steer: %{id: id}}} = state, payload) do
      if id in Map.get(payload, "entry_ids", []), do: settle_steer(state, :sent), else: state
    end

    def deliver_steer(state, _payload), do: state

    @doc false
    @spec settle_steer(TUI.t(), :sent | :not_sent | :revoked) :: TUI.t()
    def settle_steer(%{tools: %{pending_steer: nil}} = state, _status), do: state

    def settle_steer(%{tools: %{pending_steer: %{text: text}}} = state, status) do
      state
      |> put_in([Access.key!(:tools), :pending_steer], nil)
      |> Transcript.append_rows([{:space, ""}, {:steer, status, text}, {:space, ""}])
    end

    @doc false
    @spec revoke_steer(ExRatatui.Event.Key.t(), TUI.t()) :: {:noreply, TUI.t()}
    def revoke_steer(event, state) do
      case state.tools.pending_steer do
        nil ->
          Composer.edit(event, state)

        steer ->
          {state, said} = take_back(state, steer)
          {:noreply, Flash.show(state, said)}
      end
    end

    @doc false
    @spec unsteer(state :: TUI.t()) :: TUI.t()
    def unsteer(state) do
      case state.tools.pending_steer do
        nil ->
          Transcript.say(state, :lmx, Unsteer.nothing_waiting())

        steer ->
          {state, said} = take_back(state, steer)
          Transcript.say(state, :lmx, said)
      end
    end

    defp take_back(state, %{id: id}) do
      case revoke(state.session, id) do
        :ok ->
          {settle_steer(state, :revoked), Unsteer.revoked(:ok)}

        {:error, :already_sent} ->
          {state, "steer is already in a prepared request"}

        {:error, :not_running} = stopped ->
          {settle_steer(state, :not_sent), Unsteer.revoked(stopped)}
      end
    end

    defp revoke(session, id) do
      Session.revoke_steer(session, {:id, id})
    catch
      :exit, _gone -> {:error, :not_running}
    end

    # The next staged message goes when nothing else holds the screen: no
    # turn, no switch, no compaction, no modal waiting on the person, and no
    # opening question still to be answered (`History.hold/2`).
    @doc false
    @spec continue_queued(TUI.t()) :: reply()
    def continue_queued(%{resume: %{team_request: {_, _}}} = state),
      do: {:noreply, TeamLaunch.offer(state)}

    def continue_queued(%{modal: %{kind: kind}} = state)
        when kind in [
               :team_setup,
               :team_review,
               :inspector,
               :approval_review,
               :checkpoints,
               :feedback
             ],
        do: {:noreply, state}

    def continue_queued(%{history: %{queued: [], revising: nil}} = state), do: {:noreply, state}
    def continue_queued(%{history: %{queue_failed?: true}} = state), do: {:noreply, state}
    def continue_queued(%{history: %{dispatch: _pending}} = state), do: {:noreply, state}
    def continue_queued(%{references: %{skill_load: %{}}} = state), do: {:noreply, state}

    def continue_queued(%{resume: %{down: down}} = state) when not is_nil(down),
      do: {:noreply, state}

    def continue_queued(state) do
      if state.conversation.busy? or state.resume.busy? or
           not is_nil(state.turn.compacting) or not is_nil(state.tools.question_flow) or
           not is_nil(state.tools.mcp_flow) or History.held?(state.history),
         do: {:noreply, state},
         else: submit_queued(state)
    end

    defp submit_queued(%{history: %{revising: 1}} = state),
      do: {:noreply, History.hold(state, :revision)}

    defp submit_queued(%{history: %{queued: [next | _]}} = state) do
      case conversation_input(state, next) do
        {conversation, [{:prompt, _text}] = effects} ->
          # Keep the head in place, including its untrimmed text. Only the
          # session's acknowledgement can spend the input and its context.
          notes = state.conversation.pending_context -- conversation.pending_context

          Effects.run(
            %{state | conversation: conversation},
            effects,
            {:queued, Pastes.authored(next), notes}
          )

        command ->
          submit_queued_command(state, next, command)
      end
    end

    # A queued command predates the draft it would approve. Team approval
    # already opens a separate review and confirmation for that revision.
    defp submit_queued_command(state, _next, {_, [{:bug_submit, _}]}) do
      state = %{state | history: History.advance(state.history)}

      {:noreply,
       Transcript.say(state, :lmx, "Review the draft, then enter /feedback bug submit directly.")}
    end

    defp submit_queued_command(
           %{session_view: %{team_review: nil}} = state,
           _next,
           {_, [{:plan, "approve"}]}
         ) do
      state = %{state | history: History.advance(state.history)}

      {:noreply,
       Transcript.say(state, :lmx, "Review the draft with F5, then enter /plan approve directly.")}
    end

    defp submit_queued_command(state, next, command) do
      draft = Pastes.text(state)
      state = %{state | history: History.advance(state.history)}

      # Sending a queued command temporarily clears the editor. A restart
      # accepted in that gap would discard the restored text on shutdown.
      if match?({_, [:update]}, command) and draft != "" do
        {:noreply, Flash.show(state, "Skipped queued /update. Save or clear your draft first.")}
      else
        dispatch_command(state, next, command, draft)
      end
    end

    defp dispatch_command(state, next, command, draft) do
      case send_input(next, state, command) do
        {:noreply, sent} ->
          :ok = Editor.replace(sent.input, draft)
          continue_queued(sent)

        {:stop, stopped} ->
          {:stop, stopped}
      end
    end
  end
end
