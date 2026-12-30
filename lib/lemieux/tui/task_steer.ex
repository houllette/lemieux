if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TaskSteer do
    @moduledoc "Guidance to a delegate or team member while preserving the main draft."
    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias ExRatatui.Layout.Rect
    alias ExRatatui.Widgets.{Paragraph, Textarea}
    alias Lemieux.TUI
    alias Lemieux.TUI.{Screen, Takeover, TaskPanel}

    @doc false
    @spec open(state :: TUI.t(), row :: map()) :: TUI.t()
    def open(state, row) do
      form = %{
        kind: :steer,
        id: row.id,
        name: row.name,
        team?: row[:agent_type] == :team,
        input: ExRatatui.textarea_new()
      }

      state
      |> put_in([Access.key!(:modal), :form], form)
      |> put_in([Access.key!(:modal), :notice], nil)
    end

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(%Key{code: "esc"}, state), do: {:noreply, put_in(state.modal.form, nil)}
    def key(%Key{code: "enter", modifiers: ["ctrl"]}, state), do: {:noreply, submit(state)}

    def key(%Key{code: code, modifiers: modifiers}, state) do
      :ok = ExRatatui.textarea_handle_key(state.modal.form.input, code, modifiers)
      {:noreply, state}
    end

    defp submit(state) do
      form = state.modal.form
      text = form.input |> ExRatatui.textarea_get_value() |> String.trim()

      if text == "",
        do: put_in(state.modal.notice, "Enter an instruction for this agent."),
        else: TaskPanel.steer(state, form.id, text)
    end

    @doc false
    @spec paste(event :: Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(%Paste{content: content}, state) do
      :ok = ExRatatui.textarea_insert_str(state.modal.form.input, String.slice(content, 0, 8000))
      {:noreply, state}
    end

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: "down", button: "left"} = event, state) do
      geometry = geometry(Screen.panes(state))

      cond do
        Takeover.inside?(event, geometry.send) -> {:noreply, submit(state)}
        Takeover.inside?(event, geometry.back) -> {:noreply, put_in(state.modal.form, nil)}
        true -> {:noreply, state}
      end
    end

    def mouse(_event, state), do: {:noreply, state}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), Rect.t()}]
    def render(state, panes) do
      g = geometry(panes)
      form = state.modal.form

      {verb, hint} =
        if form.team?,
          do: {"Message", "Delivered to this member's inbox · an idle member may start a turn"},
          else:
            {"Steer",
             "Applied at the next model request · existing permissions and budget still apply"}

      Takeover.frame(g.area, " #{verb} #{form.name} ") ++
        [
          {%Paragraph{text: state.modal.notice || hint}, g.label},
          {%Textarea{state: form.input, wrap_mode: :word_or_glyph}, g.input},
          {%Paragraph{text: "[Ctrl-Enter Send]"}, g.send},
          {%Paragraph{text: "[Esc Back]"}, g.back}
        ]
    end

    defp geometry(panes) do
      area = Takeover.tray(panes, 8)
      inner = Takeover.tray_inner(area)
      width = inner.width
      label = Takeover.rows(inner, 0, 1)
      input = %{label | y: label.y + label.height, height: max(area.height - label.height - 3, 0)}

      footer = %{label | y: area.y + max(area.height - 2, 0)}

      send = %{footer | width: min(width, 18)}
      back = %{footer | x: footer.x + send.width, width: min(max(width - send.width, 0), 10)}
      %{area: area, label: label, input: input, send: send, back: back}
    end
  end
end
