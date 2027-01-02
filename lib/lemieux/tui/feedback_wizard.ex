if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.FeedbackWizard do
    @moduledoc """
    Local feedback about an event in the current session. The form owns a
    private textarea, so editing a note never puts it in the composer, in a
    queued message, or into the model's next request. Only Save writes.
    """
    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias Lemieux.Conversation
    alias Lemieux.Feedback.Dialogue
    alias Lemieux.TUI

    alias Lemieux.TUI.{
      Choices,
      Composer,
      Editor,
      Effects,
      Inspector,
      Modal,
      Screen,
      Transcript,
      Wizard
    }

    alias Lemieux.TUI.FeedbackWizard.{Fields, View}
    alias Lemieux.TUI.Wizard.Input

    @doc false
    @spec waiting(state :: TUI.t()) :: TUI.t()
    def waiting(state) do
      %{state | modal: %{kind: :feedback, phase: :loading, origin: {state.session, state.id}}}
    end

    @doc false
    @spec loaded(state :: TUI.t(), anchors :: [Dialogue.anchor()]) :: TUI.t()
    def loaded(%{modal: %{kind: :feedback, phase: :loading} = m} = state, anchors) do
      {conversation, effects} =
        Conversation.event(state.conversation, {:feedback_anchors, anchors})

      state = put_in(state.conversation.feedback, nil)

      case conversation.feedback do
        %Dialogue{} = dialogue ->
          %{state | modal: Fields.new(dialogue, m.origin)}

        nil ->
          {:noreply, closed} = Effects.run(Modal.close(state), effects)
          closed
      end
    end

    def loaded(state, _), do: state

    @doc false
    @spec saved(state :: TUI.t(), result :: term()) :: TUI.t()
    def saved(%{modal: %{kind: :feedback, phase: :saving}} = state, {:error, reason}),
      do: failed(state, "Could not save · #{Conversation.describe(reason)}")

    def saved(state, result) do
      state =
        if match?(%{kind: :feedback, phase: :saving}, state.modal),
          do: Modal.close(state),
          else: state

      Effects.fold(state, {:feedback_result, result})
    end

    @doc false
    @spec failed(state :: TUI.t(), text :: String.t()) :: TUI.t()
    def failed(%{modal: %{phase: :saving} = form} = state, text),
      do: %{state | modal: %{form | phase: :editing, notice: text}}

    def failed(state, text), do: state |> cancel() |> Transcript.say(:lmx, text)

    # Bug reports have their own reviewed-byte contract. Never turn a
    # keystroke or a button in the local feedback wizard into a submission.
    @doc false
    @spec bug_report(state :: TUI.t(), message :: tuple()) :: TUI.t()
    def bug_report(state, {_, {status, report}} = message)
        when status in [:ok, :preview] and is_map(report) do
      {conversation, _} = Conversation.event(state.conversation, message)
      notice = if report[:notice], do: [{:warning, report.notice}], else: []

      details = [
        {:focus, "Nothing submitted"},
        {:text, "Review the sanitized draft and edit the local file if needed."},
        {:raw, report.path},
        {:prompt, "Public destination · houllette/lemieux"},
        {:text, "To submit the reviewed bytes, close this preview and type"},
        {:answer, "/feedback bug submit"},
        {:hint, "Changes require a new preview. Keep the file to share it yourself."}
      ]

      summary = %{label: "Draft", summary: report.path, detail: notice ++ details}

      body = %{
        label: "Sanitized report",
        summary: "Markdown",
        detail: [{:raw, report.body}],
        copy: report.body
      }

      Inspector.open(%{state | conversation: conversation}, "Bug report", [
        {"Overview", [summary]},
        {"Draft", [body]}
      ])
    end

    def bug_report(state, message), do: Effects.fold(state, message)

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(event, state), do: {:noreply, act(state, Input.action(event, state), event)}

    defp act(%{modal: %{phase: :saving}} = state, _, _), do: state
    defp act(state, key, _) when key in [:cancel, :interrupt], do: cancel(state)
    defp act(%{modal: %{phase: :loading}} = state, _, _), do: state
    defp act(state, :ignore, _), do: state
    defp act(state, :enter, _), do: accept(state)
    defp act(state, :back_tab, _), do: back(state)
    defp act(%{modal: %{review?: true}} = state, :tab, _), do: move(state, 1)
    defp act(state, :tab, _), do: accept(state)
    defp act(%{modal: %{other?: true}} = state, :newline, _), do: insert(state, "\n")

    defp act(%{modal: %{other?: true}} = state, _, %Key{} = event) do
      :ok = ExRatatui.textarea_handle_key(state.modal.editor, event.code, event.modifiers)
      put_in(state.modal.notice, nil)
    end

    defp act(state, :left, _), do: back(state)
    defp act(state, :up, _), do: move(state, -1)
    defp act(state, :down, _), do: move(state, 1)
    defp act(state, :page_up, _), do: page(state, -1)
    defp act(state, :page_down, _), do: page(state, 1)

    defp act(state, :edit, %Key{code: "backspace"}),
      do: search(state, String.slice(state.modal.query, 0..-2//1))

    defp act(state, :edit, %Key{code: code, modifiers: mods}) when mods in [[], ["shift"]] do
      if String.length(code) == 1, do: insert(state, code), else: state
    end

    defp act(state, _, _), do: state

    defp cancel(state) do
      state = put_in(state.conversation.feedback, nil)
      Modal.close(state)
    end

    defp insert(%{modal: %{other?: true}} = state, text) do
      :ok = ExRatatui.textarea_insert_str(state.modal.editor, text)
      put_in(state.modal.notice, nil)
    end

    defp insert(state, text), do: search(state, state.modal.query <> text)

    defp search(%{modal: %{review?: true}} = state, text) do
      if String.starts_with?("/cancel", text), do: put_in(state.modal.query, text), else: state
    end

    defp search(state, text), do: %{state | modal: Fields.select(state.modal, text)}

    defp move(%{modal: form} = state, by),
      do: %{state | modal: Wizard.move(%{form | query: ""}, by)}

    defp page(%{modal: %{review?: true}} = state, by) do
      view = geometry(state)
      next = min(max(0, view.offset + by * max(view.page - 1, 1)), view.last)
      put_in(state.modal.body_scroll, next)
    end

    defp page(state, by) do
      last = length(Wizard.current(state.modal).options) - 1
      index = min(max(state.modal.selected + by * geometry(state).page, 0), last)
      choose(state, index)
    end

    defp choose(%{modal: form} = state, index),
      do: %{state | modal: %{form | selected: index, notice: nil, query: ""}}

    defp back(%{modal: %{editing?: true, other?: true}} = state), do: advance(state)

    defp back(%{modal: %{editing?: true}} = state),
      do: visit(state, length(state.modal.questions))

    defp back(state), do: visit(state, max(0, state.modal.index - 1))

    defp visit(state, index) do
      form = Wizard.enter(state.modal, index)
      %{state | modal: %{form | query: "", editing?: false}}
    end

    defp accept(%{modal: m} = state) do
      line = if m.other?, do: ExRatatui.textarea_get_value(m.editor), else: m.query
      view = geometry(state)

      cond do
        String.trim(line) == "/cancel" -> cancel(state)
        not view.visible? -> state
        m.query != "" and not is_nil(m.notice) -> state
        view.more? -> page(state, 1)
        m.review? -> review(state)
        true -> advance(state)
      end
    end

    defp advance(state) do
      form = Fields.validate(state.modal)
      state = %{state | modal: form}

      cond do
        form.notice != nil -> state
        form.editing? -> visit(state, length(form.questions))
        true -> visit(state, form.index + 1)
      end
    end

    defp review(state) do
      case Wizard.review(state.modal) do
        {:submit, _} -> save(state)
        {:staged, edit} -> %{state | modal: %{edit | editing?: true}}
        {:incomplete, form} -> %{state | modal: form}
      end
    end

    defp save(state) do
      with true <- state.modal.origin == {state.session, state.id} and is_nil(state.resume.down),
           :allow <- Conversation.command_decision(Choices.command_policy(state), :feedback) do
        submission = Fields.submission(state.modal)
        state = put_in(state.modal.phase, :saving)
        {:noreply, writing} = Effects.run(state, [{:feedback, submission}])
        writing
      else
        false ->
          Transcript.say(Modal.close(state), :lmx, "Session changed. Feedback was not saved.")

        {:deny, why} ->
          put_in(state.modal.notice, why)
      end
    end

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: "down", button: "left"} = event, state),
      do: {:noreply, click(state, View.hit(geometry(state), event))}

    def mouse(%Mouse{kind: kind}, %{modal: %{phase: :editing, other?: false}} = state)
        when kind in ["scroll_up", "scroll_down"] do
      by = if kind == "scroll_up", do: -1, else: 1
      {:noreply, if(state.modal.review?, do: page(state, by), else: move(state, by))}
    end

    def mouse(_, state), do: {:noreply, state}

    defp click(state, {:choice, index}), do: choose(state, index)
    defp click(state, {:edit, index}), do: review(put_in(state.modal.review_index, index))

    defp click(state, {:editor, rect, x, y}) do
      :ok = Editor.place_cursor(state.modal.editor, rect.width, rect.height, x, y)
      state
    end

    defp click(state, action), do: act(state, action, nil)

    @doc false
    @spec paste(event :: Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(%Paste{content: text}, %{modal: %{phase: :editing, other?: true}} = state),
      do: {:noreply, insert(state, Composer.line_endings(text))}

    def paste(_, state), do: {:noreply, state}

    defp geometry(state), do: View.build(state, Screen.panes(state))

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    def render(state, panes), do: state |> View.build(panes) |> View.render()
  end
end
