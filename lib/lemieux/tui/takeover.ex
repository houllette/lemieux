if Code.ensure_loaded?(ExRatatui.Layout.Rect) do
  defmodule Lemieux.TUI.Takeover do
    @moduledoc "Shared geometry and frame for TUI takeover panels."

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Widgets.Block
    alias ExRatatui.Widgets.Clear

    @doc "Anchor a panel on the composer side of the transcript, in either pane order."
    @spec area(panes :: map(), rows :: pos_integer()) :: Rect.t()
    def area(%{input: input, transcript: pane}, rows) when pane.y >= input.y + input.height,
      do: %{pane | height: min(pane.height, rows)}

    def area(panes, rows) do
      bottom = panes.input.y + panes.input.height
      height = min(rows, bottom - panes.transcript.y)
      %Rect{x: panes.input.x, y: bottom - height, width: panes.input.width, height: height}
    end

    @doc "Grow away from the composer, keeping part of the transcript visible."
    @spec tray(panes :: map(), rows :: non_neg_integer()) :: Rect.t()
    def tray(%{input: input, transcript: pane}, rows) when pane.y >= input.y + input.height,
      do: %{pane | height: tray_height(pane.height, rows)}

    def tray(panes, rows) do
      available = max(min(panes.input.y - panes.transcript.y, panes.transcript.height), 0)
      height = tray_height(available, rows)
      %Rect{x: panes.input.x, y: panes.input.y - height, width: panes.input.width, height: height}
    end

    defp tray_height(available, rows) do
      keep = if available >= 9, do: max(div(available, 3), 3), else: min(available, 1)
      min(rows, max(available - keep, 0))
    end

    @doc "The space inside a one-cell picker border."
    @spec inner(area :: Rect.t()) :: Rect.t()
    def inner(area), do: inset(area, 1, 1)

    @doc "Keeps the origin inside the tray's bounds even when it has no rows or columns."
    @spec tray_inner(area :: Rect.t()) :: Rect.t()
    def tray_inner(area), do: inset(area, min(area.width, 1), min(area.height, 1))

    defp inset(area, x, y) do
      %Rect{
        x: area.x + x,
        y: area.y + y,
        width: max(area.width - 2, 0),
        height: max(area.height - 2, 0)
      }
    end

    @doc "A row range clipped to the panel body."
    @spec rows(inner :: Rect.t(), offset :: integer(), height :: non_neg_integer()) :: Rect.t()
    def rows(%Rect{} = inner, offset, height) do
      offset = min(max(offset, 0), inner.height)
      %Rect{inner | y: inner.y + offset, height: min(height, inner.height - offset)}
    end

    @doc false
    @spec inside?(event :: map(), rect :: Rect.t()) :: boolean()
    def inside?(event, rect) do
      event.x >= rect.x and event.x < rect.x + rect.width and
        event.y >= rect.y and event.y < rect.y + rect.height
    end

    @doc "Clears and frames a panel so other content can be drawn over it."
    @spec frame(area :: Rect.t(), title_or_block :: String.t() | Block.t()) :: [
            {term(), Rect.t()}
          ]
    def frame(area, %Block{} = block), do: [{%Clear{}, area}, {block, area}]

    def frame(area, title),
      do: frame(area, %Block{title: title, borders: [:all], border_type: :rounded})
  end
end
