if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Wizard.Input do
    @moduledoc """
    Input shared by terminal forms. Editing and navigation may auto-repeat. A held
    Enter must never advance a field and then accept the review it opened.
    """

    alias ExRatatui.Event.Key
    alias Lemieux.TUI
    alias Lemieux.TUI.{Keys, Pastes}

    @doc "Map a terminal key to a form action before any feature handles it."
    @spec action(event :: Key.t(), state :: TUI.t()) :: atom()
    def action(%Key{code: "enter", modifiers: ["shift"], kind: "press"}, _), do: :newline
    def action(%Key{code: "back_tab"}, _), do: :back_tab
    def action(%Key{code: "tab", modifiers: ["shift"]}, _), do: :back_tab
    def action(%Key{code: "left", modifiers: []}, _), do: :left
    def action(%Key{code: "right", modifiers: []}, _), do: :right

    def action(event, state), do: bound(Keys.action(state.status.keys, event), event)

    defp bound(:submit, %{kind: "press"}), do: :enter
    defp bound(:submit, _), do: :ignore
    defp bound(:complete, _), do: :tab
    defp bound(:newline, _), do: :newline
    defp bound(:previous, _), do: :up
    defp bound(:next, _), do: :down
    defp bound(:dismiss, _), do: :cancel
    defp bound(key, _) when key in [:interrupt, :page_up, :page_down], do: key
    defp bound(_, %{code: "enter"}), do: :ignore
    defp bound(_, _), do: :edit

    @doc "Show the submit binding in hints, including when the host has rebound Enter."
    @spec submit_label(state :: TUI.t()) :: String.t()
    def submit_label(state), do: binding_label(state, :submit, "enter", "Enter")

    @doc false
    @spec complete_label(state :: TUI.t()) :: String.t()
    def complete_label(state), do: binding_label(state, :complete, "tab", "Tab")

    @doc false
    @spec dismiss_label(state :: TUI.t()) :: String.t()
    def dismiss_label(state), do: binding_label(state, :dismiss, "esc", "Esc")

    defp binding_label(%{status: %{keys: %Keys{} = keys}}, action, code, label) do
      if Keys.action(keys, %{code: code, modifiers: []}) == action do
        label
      else
        name = Atom.to_string(action)

        Enum.find_value(Keys.to_map(keys), String.capitalize(name), fn
          {binding, ^name} -> binding
          _ -> nil
        end)
      end
    end

    defp binding_label(_, _, _, label), do: label

    @doc "Give the form a separate undo history and keep the exact composer and pasted text."
    @spec open(state :: TUI.t(), flow :: map()) :: {TUI.t(), map()}
    def open(state, flow) do
      saved = {state.input, state.terminal.pastes}

      {Pastes.clear(%{state | input: ExRatatui.textarea_new()}),
       Map.put(flow, :saved_editor, saved)}
    end

    @doc "Return the original editor including cursor, selection and collapsed paste metadata."
    @spec restore(state :: TUI.t(), flow :: map()) :: TUI.t()
    def restore(state, %{saved_editor: {editor, pastes}}),
      do: %{state | input: editor, terminal: %{state.terminal | pastes: pastes}}

    def restore(state, _), do: state
  end
end
