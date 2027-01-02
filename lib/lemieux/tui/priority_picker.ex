if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.PriorityPicker do
    @moduledoc "Presents the active connection's advertised service tiers."

    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.Provider.Priority
    alias Lemieux.TUI
    alias Lemieux.TUI.Effects
    alias Lemieux.TUI.Keys
    alias Lemieux.TUI.Modal
    alias Lemieux.TUI.Takeover
    alias Lemieux.TUI.Wizard.View
    alias Lemieux.TUI.WizardStyle

    @doc false
    @spec open(TUI.t()) :: TUI.t()
    def open(%{conversation: conversation} = state) do
      active = conversation.priority || Priority.requested(fast_mode: conversation.fast_mode)
      choices = state.catalog.priority_tiers
      index = Enum.find_index(choices, &(elem(&1, 0) == active)) || 0
      %{state | modal: %{kind: :priority_picker, choices: choices, index: index}}
    end

    @doc false
    @spec key(ExRatatui.Event.Key.t(), TUI.t()) :: {:noreply, TUI.t()}
    def key(event, state) do
      case Keys.action(state.status.keys, event) do
        action when action in [:dismiss, :interrupt] ->
          {:noreply, Modal.close(state)}

        :previous ->
          {:noreply, step(state, -1)}

        :next ->
          {:noreply, step(state, 1)}

        :submit ->
          {tier, _description} = Enum.at(state.modal.choices, state.modal.index)
          Effects.run(Modal.close(state), [{:set_priority, tier}])

        _other ->
          {:noreply, state}
      end
    end

    defp step(state, by) do
      index = Integer.mod(state.modal.index + by, length(state.modal.choices))
      put_in(state.modal.index, index)
    end

    @doc false
    @spec paste(ExRatatui.Event.Paste.t(), TUI.t()) :: {:noreply, TUI.t()}
    def paste(_event, state), do: {:noreply, state}

    @doc false
    @spec render(TUI.t(), map()) :: list()
    def render(state, panes) do
      area = Takeover.area(panes, length(state.modal.choices) + 3)

      body = Takeover.inner(area)

      look = WizardStyle.for_state(state)

      rows =
        state.modal.choices
        |> View.visible(state.modal.index, max(body.height - 1, 0))
        |> Enum.with_index()
        |> Enum.map(fn {{{tier, description}, index}, row} ->
          item = %{label: String.capitalize(tier), description: description}
          widget = WizardStyle.choice(item, index == state.modal.index, body.width, look)
          {nil, widget, Takeover.rows(body, row, 1)}
        end)

      footer = %Paragraph{text: "Enter applies to the next request · Esc close", style: look.hint}

      View.render(
        area,
        " Priority ",
        look,
        rows ++ [{nil, footer, Takeover.rows(body, body.height - 1, 1)}]
      )
    end
  end
end
