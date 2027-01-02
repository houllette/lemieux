if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Wizard.View do
    @moduledoc """
    A form describes each visible item once as an action, widget and rectangle.
    Drawing and pointer input use those same rectangles, including wrapped buttons.
    """
    alias ExRatatui.Layout.Rect
    alias Lemieux.TUI.{Takeover, Width, WizardStyle}

    @type item :: {term(), term(), Rect.t()}

    @doc "Prefer a tray above the draft, falling back to the full pane for small windows."
    @spec tray(panes :: map(), rows :: pos_integer(), minimum :: pos_integer()) :: Rect.t()
    def tray(panes, rows, minimum) do
      tray = Takeover.tray(panes, rows)
      if tray.height >= minimum, do: tray, else: Takeover.area(panes, rows)
    end

    @doc "Show the selected row and as many preceding items as will fit."
    @spec visible(items :: list(), index :: integer() | nil, count :: non_neg_integer()) :: [
            {term(), non_neg_integer()}
          ]
    def visible(items, index, count) do
      first = max((index || 0) - count + 1, 0)
      items |> Enum.slice(first, count) |> Enum.with_index(first)
    end

    @doc "Draw the form and omit controls clipped away by a resize."
    @spec render(
            area :: Rect.t(),
            title :: String.t(),
            look :: WizardStyle.t(),
            items :: [item()]
          ) :: [{term(), Rect.t()}]
    def render(area, title, look, items) do
      Takeover.frame(area, WizardStyle.block(title, look)) ++
        for {_, widget, rect} <- items, rect.width > 0 and rect.height > 0, do: {widget, rect}
    end

    @doc "Resolve a click, giving editors coordinates relative to the visible text."
    @spec hit(items :: [item()], event :: map()) :: term()
    def hit(items, event) do
      Enum.find_value(items, fn {action, _, rect} ->
        if Takeover.inside?(event, rect), do: target(action, rect, event)
      end)
    end

    defp target(:editor, rect, event), do: {:editor, rect, event.x - rect.x, event.y - rect.y}
    defp target(action, _, _), do: action

    @doc "Reserve enough rows for these labels at the current cell width."
    @spec button_height(buttons :: [{atom(), String.t()}], width :: non_neg_integer()) ::
            pos_integer()
    def button_height(buttons, width) do
      {_, {_, row}} = layout(buttons, width)
      row + 1
    end

    @doc "Places footer control buttons into wrapped cell rectangles inside `inner`."
    @spec place_buttons(
            buttons :: [{atom(), String.t()}],
            inner :: Rect.t(),
            top :: non_neg_integer()
          ) :: [{atom(), String.t(), Rect.t()}]
    def place_buttons(buttons, inner, top) do
      {positions, _} = layout(buttons, inner.width)

      for {action, label, x, y, width} <- positions do
        row = Takeover.rows(inner, top + y, 1)
        {action, label, %{row | x: inner.x + x, width: width}}
      end
    end

    defp layout(buttons, available) do
      Enum.map_reduce(buttons, {0, 0}, fn {action, label}, {x, y} ->
        width = min(Width.of(label), available)
        {x, y} = if x + width > available, do: {0, y + 1}, else: {x, y}
        {{action, label, x, y, width}, {x + width + 1, y}}
      end)
    end
  end
end
