if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.DiffPanel.View do
    @moduledoc false
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.TUI
    alias Lemieux.TUI.{Art, Responsive, RichText, Screen, Takeover}
    alias Lemieux.TUI.Wizard.{Picker, View}

    @doc "Reserve the selected path and footer before sizing the file or patch viewport."
    @spec layout(state :: TUI.t(), panes :: map()) :: map()
    def layout(%{modal: modal} = state, panes) do
      action = action(modal)
      view = Picker.layout(state, panes, 100, 1, action)
      body = Takeover.rows(view.inner, 1, view.page)
      Map.merge(view, %{body: body, visible?: view.visible? and view.page >= 4})
    end

    defp action(%{view: :preview}), do: "Files"
    defp action(%{selected: nil}), do: "Patch"

    defp action(%{selected: path}),
      do: if(String.ends_with?(path, "/"), do: "Toggle", else: "Patch")

    @doc "Measure the current viewport for paging, scrolling and hit testing."
    @spec page(state :: TUI.t()) :: map()
    def page(state), do: layout(state, Screen.panes(state))

    @doc "Render the selected patch at the same width used to clamp its scroll offset."
    @spec patch(state :: TUI.t(), view :: map()) :: list()
    def patch(state, view),
      do: RichText.lines(state.modal.preview, max(view.body.width, 1), Screen.theme(state))

    @doc "Draw the working tree, literal file list or selected patch."
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    def render(state, panes) do
      view = layout(state, panes)
      view |> content(state) |> Picker.render(title(state.modal))
    end

    defp title(%{view: :preview}), do: "/diff · Patch"
    defp title(%{files: []}), do: "/diff · Working tree"
    defp title(modal), do: "/diff · " <> modal.notice

    @doc "Translate a click into a picker action or a position relative to the file tree."
    @spec hit(state :: TUI.t(), event :: map()) :: term()
    def hit(state, event) do
      view = state |> page() |> content(state)

      case View.hit(view.items, event) do
        :tree -> {:click, event.x - view.body.x, event.y - view.body.y}
        action -> action
      end
    end

    defp content(%{visible?: false} = view, _), do: Picker.finish(view, [], [], false)

    defp content(view, %{modal: %{view: :preview} = modal} = state) do
      lines = patch(state, view)
      top = min(modal.offset, max(0, length(lines) - view.page))
      text = %Paragraph{text: Enum.slice(lines, top, view.page), wrap: false}
      items = [path(view, modal), {nil, text, view.body}]

      hints = [
        view.close,
        "#{top + 1}/#{length(lines)}",
        "↑↓ scroll",
        "PgUp/PgDn page",
        "r refresh"
      ]

      Picker.finish(view, items, hints, true)
    end

    defp content(view, %{modal: %{files: [], notice: notice}}) do
      text = %Paragraph{text: notice, style: view.look.text, wrap: true}
      Picker.finish(view, [{nil, text, view.body}], [view.close, "r refresh"], false)
    end

    defp content(view, %{modal: modal} = state) do
      items = [path(view, modal) | files(view, state)]

      folders = if modal.tree, do: "←→ folders"
      hints = [view.close, "↑↓ move", folders, "PgUp/PgDn page", "r refresh"]
      Picker.finish(view, items, hints, true)
    end

    defp path(view, modal) do
      file = Enum.find(modal.files, &(&1.tree_path == modal.selected))
      label = if file, do: file.display, else: modal.selected || ""

      text = %Paragraph{
        text: Responsive.fit_tail(label, view.inner.width),
        style: view.look.focus
      }

      {nil, text, Takeover.rows(view.inner, 0, 1)}
    end

    defp files(view, %{modal: %{tree: nil} = modal}) do
      i = Enum.find_index(modal.files, &(&1.tree_path == modal.selected))

      Picker.choices(view, modal.files, i, 1, fn file ->
        %{label: Responsive.fit_tail(file.tree_path, view.inner.width - 2)}
      end)
    end

    defp files(view, %{modal: modal} = state) do
      lines = Art.lines(modal.tree, modal.notice, view.body.width, Screen.theme(state))
      [{:tree, %Paragraph{text: lines, wrap: false}, view.body}]
    end
  end
end
