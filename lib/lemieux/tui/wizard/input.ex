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
    def submit_label(%{status: %{keys: %Keys{} = keys}}) do
      if Keys.action(keys, %{code: "enter", modifiers: []}) == :submit do
        "Enter"
      else
        Enum.find_value(Keys.to_map(keys), "Submit", fn
          {binding, "submit"} -> binding
          _ -> nil
        end)
      end
    end

    def submit_label(_), do: "Enter"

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
