if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.PriorityPicker do
    @moduledoc "Presents the active connection's advertised service tiers."

    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias Lemieux.Conversation
    alias Lemieux.Provider.Priority
    alias Lemieux.TUI
    alias Lemieux.TUI.{Choices, CommandResult, Effects, Modal, Screen}
    alias Lemieux.TUI.Wizard.{Input, Picker, View}

    @doc false
    @spec open(state :: TUI.t()) :: TUI.t()
    def open(%{conversation: conversation} = state) do
      active = conversation.priority || Priority.requested(fast_mode: conversation.fast_mode)
      policy = Choices.command_policy(state)

      choices =
        Enum.filter(state.catalog.priority_tiers, fn {tier, _} ->
          Conversation.command_decision(policy, {:set_priority, tier}) == :allow
        end)

      case choices do
        [] ->
          CommandResult.put(state, "Priority", "This host offers no selectable tiers")

        [{^active, description}] ->
          CommandResult.put(
            state,
            "Priority",
            String.capitalize(active) <> " · only tier available",
            hint: description
          )

        choices ->
          index = Enum.find_index(choices, &(elem(&1, 0) == active)) || 0

          %{
            state
            | modal: %{
                kind: :priority_picker,
                choices: choices,
                index: index,
                active: active,
                session: state.session
              }
          }
      end
    end

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(event, state), do: act(state, Input.action(event, state))

    defp act(state, action) when action in [:cancel, :interrupt],
      do: {:noreply, Modal.close(state)}

    defp act(state, :up), do: step(state, -1)
    defp act(state, :down), do: step(state, 1)
    defp act(state, :page_up), do: act(state, {:select, 0})
    defp act(state, :page_down), do: act(state, {:select, length(state.modal.choices) - 1})
    defp act(state, {:select, index}), do: {:noreply, put_in(state.modal.index, index)}

    defp act(%{modal: m} = state, :enter) do
      {tier, _description} = choice = Enum.at(m.choices, m.index)

      cond do
        not view(state, Screen.panes(state)).visible? ->
          {:noreply, state}

        m.session != state.session or choice not in state.catalog.priority_tiers ->
          {:noreply,
           CommandResult.put(
             Modal.close(state),
             "Priority",
             "Connection changed · reopen /priority",
             tone: :warning
           )}

        true ->
          Effects.run(Modal.close(state), [{:set_priority, tier}])
      end
    end

    defp act(state, _), do: {:noreply, state}

    defp step(state, by),
      do: act(state, {:select, Integer.mod(state.modal.index + by, length(state.modal.choices))})

    @doc false
    @spec paste(event :: Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(_event, state), do: {:noreply, state}

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: "scroll_up"}, state), do: act(state, :up)
    def mouse(%Mouse{kind: "scroll_down"}, state), do: act(state, :down)

    def mouse(%Mouse{kind: "down", button: "left"} = event, state),
      do: act(state, View.hit(view(state, Screen.panes(state)).items, event))

    def mouse(_, state), do: {:noreply, state}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    def render(state, panes), do: Picker.render(view(state, panes), "Priority")

    defp view(%{modal: m} = state, panes) do
      view = Picker.layout(state, panes, length(m.choices), 0, "Apply")

      choices =
        Picker.choices(view, m.choices, m.index, 0, fn {tier, description} ->
          label = String.capitalize(tier) <> if(tier == m.active, do: " (current)", else: "")
          %{label: label, description: description}
        end)

      Picker.finish(
        view,
        choices,
        "Esc close · next request · faster service may cost more",
        true
      )
    end
  end
end
