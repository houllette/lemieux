if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TaskSteer do
    @moduledoc "Guidance to a delegate or team member while preserving the main draft."
    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias ExRatatui.Layout.Rect
    alias ExRatatui.Widgets.{Paragraph, Textarea}
    alias Lemieux.TUI
    alias Lemieux.TUI.{Editor, Screen, Takeover, TaskPanel, WizardStyle}
    alias Lemieux.TUI.Wizard.View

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
      if usable?(geometry(Screen.panes(state))), do: send_message(state), else: state
    end

    defp send_message(state) do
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
      g = geometry(Screen.panes(state))

      case View.hit(widgets(state, g, WizardStyle.for_state(state)), event) do
        :send ->
          {:noreply, submit(state)}

        :back ->
          {:noreply, put_in(state.modal.form, nil)}

        {:editor, rect, x, y} ->
          :ok = Editor.place_cursor(state.modal.form.input, rect.width, rect.height, x, y)
          {:noreply, state}

        _ ->
          {:noreply, state}
      end
    end

    def mouse(_event, state), do: {:noreply, state}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), Rect.t()}]
    def render(state, panes) do
      g = geometry(panes)
      look = WizardStyle.for_state(state)
      verb = if state.modal.form.team?, do: "Message", else: "Steer"
      View.render(g.area, " #{verb} #{state.modal.form.name} ", look, widgets(state, g, look))
    end

    defp usable?(g), do: g.send.width >= 17 and g.input.height > 0

    defp widgets(state, g, look) do
      if usable?(g) do
        controls(state, g, look)
      else
        [{nil, %Paragraph{text: "Enlarge window · Esc back", style: look.warning}, g.label}]
      end
    end

    defp controls(state, g, look) do
      form = state.modal.form

      {hint, style} =
        cond do
          state.modal.operation ->
            {"Sending…", look.activity}

          state.modal.notice ->
            {state.modal.notice, look.error}

          form.team? ->
            {"Delivered to this member's inbox · an idle member may start a turn", look.hint}

          true ->
            {"Applied at the next model request · existing permissions and budget still apply",
             look.hint}
        end

      [
        {nil, %Paragraph{text: hint, style: style}, g.label},
        {:editor, %Textarea{state: form.input, wrap_mode: :word_or_glyph}, g.input},
        {:send, %Paragraph{text: "[Ctrl-Enter Send]", style: look.primary}, g.send},
        {:back, %Paragraph{text: "[Esc Back]", style: look.hint}, g.back}
      ]
    end

    @doc false
    @spec area(panes :: map()) :: Rect.t()
    def area(panes), do: View.tray(panes, 8, 5)

    defp geometry(panes) do
      area = area(panes)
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
