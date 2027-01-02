if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.QuestionInteraction do
    @moduledoc """
    Input for both tabbed questionnaires. The owner supplies field validation,
    conditional steps, cancellation and the effect of a confirmed submission.
    """

    alias ExRatatui.Event.Key
    alias Lemieux.Session

    alias Lemieux.TUI.{
      Composer,
      Editor,
      Flash,
      QuestionFlow,
      QuestionPanel,
      QuestionSelection,
      Screen,
      Takeover,
      Transcript,
      Turn,
      Wizard
    }

    alias Lemieux.TUI.Wizard.Input

    @doc false
    @spec key(Key.t(), map(), map()) :: tuple()
    def key(%Key{code: code, modifiers: mods} = event, state, ctx) do
      if code in ["c", "C"] and "ctrl" in mods and "shift" in mods do
        QuestionSelection.keyboard_copy(state)
      else
        handle(event, state, state.tools.question_flow, %{
          edit: ctx.edit,
          cancel: &cancel_questions/1,
          submit: &submit_questions(&1, &2, ctx),
          validate: &QuestionFlow.text_answer/2,
          next: fn _question, next -> next end
        })
      end
    end

    @doc "Route a form action while leaving the owner in charge of its effects."
    @spec handle(event :: Key.t(), state :: map(), flow :: map(), owner :: map()) :: tuple()
    def handle(event, state, flow, owner) do
      action = Input.action(event, state)

      if action == :ignore do
        {:noreply, state}
      else
        flow = if action in [:page_up, :page_down], do: flow, else: Map.delete(flow, :selection)
        state = state |> Composer.reveal_cursor() |> put_flow(flow)
        dispatch(action, event, state, flow, owner)
      end
    end

    @doc "Place the cursor, scroll the server form, or delegate selection of agent text."
    @spec mouse(event :: ExRatatui.Event.Mouse.t(), state :: map(), flow :: map()) :: tuple()
    def mouse(event, state, flow) do
      panes = Screen.panes(state)
      rect = QuestionPanel.editor_area(flow, panes)

      cond do
        event.kind == "down" and event.button == "left" and not is_nil(rect) and
            Takeover.inside?(event, rect) ->
          :ok =
            Editor.place_cursor(
              state.input,
              rect.width,
              rect.height,
              event.x - rect.x,
              event.y - rect.y
            )

          {:noreply, Composer.reveal_cursor(state)}

        flow[:kind] != :mcp ->
          QuestionSelection.mouse(event, state)

        event.kind in ["scroll_up", "scroll_down"] ->
          by = if event.kind == "scroll_up", do: -3, else: 3

          {:noreply,
           put_in(state.tools.mcp_flow.questionnaire, QuestionPanel.scroll(flow, panes, by))}

        true ->
          {:noreply, state}
      end
    end

    @doc "Insert a paste into the visible editor without activating any keys."
    @spec paste(text :: String.t(), state :: map(), flow :: map()) :: tuple()
    def paste(text, state, flow)
        when is_binary(text) and text != "" and (flow.other? or not is_nil(flow.note_option)) do
      :ok = ExRatatui.textarea_insert_str(state.input, Composer.line_endings(text))
      {:noreply, state |> Composer.reveal_cursor() |> put_flow(%{flow | notice: nil})}
    end

    def paste(_, state, _), do: {:noreply, state}

    defp dispatch(:newline, _, state, flow, _), do: paste("\n", state, flow)
    defp dispatch(:interrupt, _, state, _, owner), do: owner.cancel.(state)
    defp dispatch(:cancel, _, state, %{note_option: nil}, owner), do: owner.cancel.(state)

    defp dispatch(:cancel, _, state, flow, _) do
      next = flow |> QuestionFlow.stash_editor(value(state)) |> QuestionFlow.cancel_note()
      update(state, next)
    end

    defp dispatch(page, _, state, flow, _) when page in [:page_up, :page_down] do
      by = if page == :page_up, do: -3, else: 3
      next = QuestionPanel.scroll(flow, Screen.panes(state), by)
      {:noreply, put_flow(state, next)}
    end

    defp dispatch(tab, _, state, flow, owner) when tab in [:tab, :back_tab] do
      by = if tab == :back_tab, do: -1, else: 1
      flow = leave(flow, value(state), owner)
      update(state, Wizard.tab(flow, by))
    end

    defp dispatch(:enter, _, state, flow, owner) do
      if QuestionPanel.usable?(flow, Screen.panes(state)),
        do: accept(state, flow, owner),
        else: {:noreply, put_flow(state, %{flow | body_scroll: 0})}
    end

    defp dispatch(action, event, state, %{note_option: nil} = flow, owner)
         when action in [:up, :down] do
      if match?(%{type: type} when type in ["text", "number"], Wizard.current(flow)) do
        edit(event, state, flow, owner)
      else
        flow = QuestionFlow.stash_editor(flow, value(state))
        update(state, Wizard.move(%{flow | other?: false}, if(action == :up, do: -1, else: 1)))
      end
    end

    defp dispatch(_, event, state, flow, owner) when flow.other? or not is_nil(flow.note_option),
      do: edit(event, state, flow, owner)

    defp dispatch(action, _, state, flow, _) when action in [:left, :right],
      do: update(state, Wizard.tab(flow, if(action == :left, do: -1, else: 1)))

    defp dispatch(:edit, %Key{code: code, modifiers: []}, state, %{review?: false} = flow, _) do
      if flow[:kind] == :mcp, do: {:noreply, state}, else: shortcut(code, state, flow)
    end

    defp dispatch(_, _, state, _, _), do: {:noreply, state}

    defp shortcut(" ", state, flow), do: update(state, QuestionFlow.toggle(flow))
    defp shortcut("n", state, flow), do: update(state, QuestionFlow.edit_note(flow))

    defp shortcut(digit, state, flow) when digit in ~w(1 2 3 4 5 6),
      do: update(state, QuestionFlow.rank(flow, String.to_integer(digit)))

    defp shortcut(_, state, _), do: {:noreply, state}

    defp edit(event, state, flow, owner),
      do: owner.edit.(event, put_flow(state, %{flow | notice: nil}))

    defp value(state), do: ExRatatui.textarea_get_value(state.input)

    # A Tab out of a field is an edit too. Keep invalid drafts available
    # for repair, but never send the answer they replaced.
    defp leave(%{other?: true} = flow, text, owner),
      do: Wizard.validate(flow, text, owner.validate.(flow, text))

    defp leave(%{note_option: note} = flow, text, _) when not is_nil(note) do
      case QuestionFlow.save_note(flow, text) do
        {:empty, _} -> QuestionFlow.stash_editor(flow, text)
        {_, next} -> next
      end
    end

    defp leave(flow, _, _), do: flow

    defp accept(state, %{other?: true} = flow, owner) do
      next = leave(flow, value(state), owner)

      if next.notice,
        do: {:noreply, put_flow(state, next)},
        else: update(state, Wizard.tab(next, 1))
    end

    defp accept(state, %{note_option: note} = flow, _) when not is_nil(note) do
      case QuestionFlow.save_note(flow, value(state)) do
        {:empty, _} -> {:noreply, put_flow(state, %{flow | notice: "Enter a note or press Esc."})}
        {:staged, next} -> update(state, Wizard.tab(next, 1))
        {:saved, next} -> update(state, next)
      end
    end

    defp accept(state, flow, owner) do
      case QuestionFlow.choose(flow) do
        {:submit, complete} ->
          owner.submit.(state, complete)

        {:staged, next} ->
          update(state, owner.next.(Wizard.current(flow), next))

        {:incomplete, %{notice: nil} = next} ->
          update(state, %{next | notice: "Rank every option before continuing."})

        {_, next} ->
          update(state, next)
      end
    end

    defp update(state, flow) do
      text =
        cond do
          flow.review? -> ""
          flow.other? -> QuestionFlow.other_text(flow)
          flow.note_option == :question -> QuestionFlow.note_text(flow)
          is_binary(flow.note_option) -> QuestionFlow.note_text(flow, flow.note_option)
          true -> ""
        end

      :ok = Editor.replace(state.input, text)
      {:noreply, put_flow(state, flow)}
    end

    defp put_flow(state, %{kind: :mcp} = flow) do
      manager = state.tools.mcp_flow
      put_in(state.tools.mcp_flow, %{manager | questionnaire: flow, notice: nil})
    end

    defp put_flow(state, flow), do: put_in(state.tools.question_flow, flow)

    defp cancel_questions(state) do
      state = clear_question(state, state.tools.question_flow)
      :ok = Session.cancel(state.session)
      state = put_in(state.conversation.approvals, [])
      {:noreply, %{state | exit_armed: nil}}
    end

    defp submit_questions(state, %{deferred?: true} = flow, _ctx) do
      case Session.answer(state.session, flow.call_id, QuestionFlow.response(flow), :continue) do
        {:ok, disposition} ->
          state = clear_question(state, flow)

          state = if disposition == :continuing, do: Turn.started(state), else: state

          {:noreply, Transcript.say(state, :lmx, answer_status(disposition))}

        {:error, :unknown_call} ->
          {:noreply,
           Flash.show(clear_question(state, flow), "that question is no longer pending")}

        {:error, :invalid_answer} ->
          {:noreply, Flash.show(state, "answer could not be saved · revise it and try again")}
      end
    end

    defp submit_questions(state, flow, ctx) do
      ctx.run.(clear_question(state, flow), [
        {:answer, flow.call_id, QuestionFlow.response(flow)}
      ])
    end

    defp answer_status(:queued), do: "Answer received · waiting for the next model request"
    defp answer_status(:continuing), do: "Answer received · continuing the task"
    defp answer_status(:saved), do: "Answer saved · send a prompt to use it"

    defp clear_question(state, flow) do
      state = Input.restore(state, flow)
      conversation = %{state.conversation | asking: nil, question: nil}

      state
      |> put_in([Access.key!(:tools), :question_flow], nil)
      |> Map.put(:conversation, conversation)
    end
  end
end
