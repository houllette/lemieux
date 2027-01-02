if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.CheckpointPicker do
    @moduledoc """
    Select saved turns and review the files that would be put back.

    Read and write jobs use the same session-bound dispatch as a workflow,
    so another turn cannot start between review and restore. The state holds
    the actual count even in a terminal too small to draw a slider.
    """
    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias Lemieux.Checkpoint.Preview
    alias Lemieux.Conversation
    alias Lemieux.Conversation.Command
    alias Lemieux.Environment
    alias Lemieux.TUI
    alias Lemieux.TUI.CheckpointPicker.View
    alias Lemieux.TUI.{Choices, Effects, Modal, PromptDispatch, Screen, Transcript}
    alias Lemieux.TUI.Wizard.Input

    @doc false
    @spec open(state :: TUI.t(), action :: Preview.action()) :: TUI.t()
    def open(state, action) do
      store = state.tool_choices[:checkpoints]
      id = state.id

      if store && id do
        modal = %{
          kind: :checkpoints,
          origin: {state.session, id, store},
          action: action,
          phase: :loading,
          token: nil,
          offset: 0,
          preview: nil,
          tree: nil,
          turns: [],
          count: 1,
          slider: nil,
          notice: nil
        }

        load(%{state | modal: modal}, action)
      else
        Transcript.say(state, :lmx, Command.Undo.off())
      end
    end

    defp load(state, {:rewind, _}) do
      {_, id, store} = state.modal.origin
      request(state, :loading, fn -> Preview.turns(store, id) end)
    end

    defp load(state, action), do: preview(state, action)

    defp request(state, phase, work) do
      token = make_ref()
      modal = %{state.modal | phase: phase, token: token, notice: nil}
      PromptDispatch.workflow(%{state | modal: modal}, fn -> {:checkpoint, token, work.()} end)
    end

    defp environment(state), do: state.references.environment || Environment.local()

    defp preview(state, action) do
      {_, id, store} = state.modal.origin
      env = environment(state)
      request(state, :reading, fn -> Preview.build(store, id, action, env) end)
    end

    @doc false
    @spec answer(state :: TUI.t(), token :: reference(), result :: term()) :: TUI.t()
    def answer(%{modal: %{kind: :checkpoints, token: token} = m} = state, token, result) do
      case {m.phase, result} do
        {:loading, {:ok, turns}} ->
          {:rewind, desired} = m.action
          setup = %{m | turns: turns, phase: :select}
          %{state | modal: select(setup, desired)}

        {:reading, {:ok, data}} ->
          %{state | modal: %{m | phase: :review, preview: data, offset: 0, tree: View.tree(data)}}

        _ ->
          state |> Modal.close() |> finish(m.action, result)
      end
    end

    def answer(state, _, _), do: state

    defp finish(state, _, {:error, :stale_preview}),
      do:
        Transcript.say(
          state,
          :lmx,
          "Files or checkpoints changed. Nothing applied. Reopen the command to review them."
        )

    defp finish(state, _, {:error, {:interrupted, why, completed}}) do
      state
      |> Effects.fold({:rewind_result, {:ok, completed}})
      |> Transcript.say(
        :lmx,
        "Rewind stopped early · #{Conversation.describe(why)}. Check the remaining turns."
      )
    end

    defp finish(state, {:rewind, _}, result), do: Effects.fold(state, {:rewind_result, result})
    defp finish(state, _, result), do: Effects.fold(state, {:undo_result, result})

    defp select(m, desired) do
      max = length(m.turns)
      count = min(max(desired, 1), max)
      notice = if desired > max, do: "Only #{max} recorded turns available."
      %{m | count: count, notice: notice, slider: View.slider(count, max)}
    end

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(%Key{code: "y", kind: "press", modifiers: []}, state),
      do: {:noreply, act(state, :confirm)}

    def key(event, state), do: {:noreply, act(state, Input.action(event, state))}

    defp act(%{modal: %{phase: :committing}} = state, _), do: state
    defp act(state, key) when key in [:cancel, :interrupt], do: Modal.close(state)
    defp act(%{modal: %{phase: :select}} = state, key), do: choose(state, key)
    defp act(%{modal: %{phase: :review}} = state, key), do: review(state, key)
    defp act(state, _), do: state

    defp choose(state, :enter) do
      if geometry(state).visible?,
        do: authorized(state, {:rewind, state.modal.count}, &preview/2),
        else: state
    end

    defp choose(state, key) when key in [:right, :up, :page_up, :left, :down, :page_down] do
      by =
        case key do
          :page_up -> 10
          :page_down -> -10
          k when k in [:right, :up] -> 1
          _ -> -1
        end

      count = min(length(state.modal.turns), state.modal.count + by)
      %{state | modal: select(state.modal, count)}
    end

    defp choose(state, _), do: state

    defp review(%{modal: %{turns: [_ | _]} = m} = state, key) when key in [:left, :back_tab],
      do: %{state | modal: %{m | phase: :select, preview: nil, tree: nil, notice: nil}}

    defp review(state, :confirm) do
      if geometry(state).confirm?,
        do: authorized(state, state.modal.preview.action, &commit/2),
        else: state
    end

    defp review(state, key) when key in [:up, :down, :page_up, :page_down] do
      g = geometry(state)
      step = if key in [:page_up, :page_down], do: max(g.page - 1, 1), else: 1
      by = if key in [:up, :page_up], do: -step, else: step
      put_in(state.modal.offset, min(max(g.offset + by, 0), g.last))
    end

    defp review(state, _), do: state

    defp authorized(state, action, run) do
      current = {state.session, state.id, state.tool_choices[:checkpoints]}
      decision = Conversation.command_decision(Choices.command_policy(state), effect(action))

      cond do
        current != state.modal.origin or not is_nil(state.resume.down) ->
          Transcript.say(Modal.close(state), :lmx, "Session changed. Reopen the command.")

        state.conversation.busy? or is_map(state.history[:dispatch]) ->
          put_in(state.modal.notice, "Wait for the active request to finish.")

        match?({:deny, _}, decision) ->
          put_in(state.modal.notice, elem(decision, 1))

        true ->
          run.(state, action)
      end
    end

    defp effect({:rewind, count}), do: {:rewind, count, false}
    defp effect(action), do: {action, false}

    defp commit(state, _) do
      {_, id, store} = state.modal.origin
      data = state.modal.preview
      env = environment(state)
      request(state, :committing, fn -> Preview.commit(store, id, data, env) end)
    end

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: "scroll_up"}, state), do: {:noreply, act(state, :up)}
    def mouse(%Mouse{kind: "scroll_down"}, state), do: {:noreply, act(state, :down)}

    def mouse(%Mouse{kind: "down", button: "left"} = event, state),
      do: {:noreply, act(state, View.hit(geometry(state), event))}

    def mouse(_, state), do: {:noreply, state}

    @doc false
    @spec paste(event :: Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(_, state), do: {:noreply, state}

    defp geometry(state), do: View.build(state, Screen.panes(state))

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    def render(state, panes), do: state |> View.build(panes) |> View.render()
  end
end
