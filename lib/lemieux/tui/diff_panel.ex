if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.DiffPanel do
    @moduledoc """
    `/diff`'s changed-file tree and a scrollable per-file patch.

    Status and patches run in supervised tasks through the session environment.
    The panel owns no filesystem operation. A token associates each reply with
    the panel that requested it; closing, refreshing or switching sessions
    makes late replies harmless. Display paths escape controls and retain the
    raw Git path separately, including renames and literal pathspec syntax.
    """
    alias ExRatatui.Event.{Key, Mouse}
    alias ExRatatui.Layout.Rect
    alias Lemieux.Conversation.Command.Diff
    alias Lemieux.TUI
    alias Lemieux.TUI.{Art, Blocks, Lifecycle, Modal, Screen}
    alias Lemieux.TUI.DiffPanel.View
    alias Lemieux.TUI.Wizard.Input

    @doc false
    @spec open(state :: TUI.t()) :: TUI.t()
    def open(state) do
      token = make_ref()

      state = %{
        state
        | modal: %{
            kind: :diff,
            token: token,
            session: state.session,
            loading?: true,
            files: [],
            tree: nil,
            selected: nil,
            preview: [],
            offset: 0,
            view: :tree,
            notice: "Reading working tree…",
            pending: nil
          }
      }

      request(state, fn environment, cwd -> {:diff_files, token, Diff.files(environment, cwd)} end)
    end

    @doc false
    @spec answer(state :: TUI.t(), message :: tuple()) :: TUI.t()
    def answer(
          %TUI{session: session, modal: %{kind: :diff, session: session, token: token}} = state,
          {:diff_files, token, {:ok, result}}
        ) do
      files =
        result.files
        |> Enum.with_index()
        |> Enum.map(fn {file, index} ->
          display = display_path(file.path)

          tree_path =
            if String.length(display) > 220,
              do: String.slice(display, 0, 200) <> "…#{index}",
              else: display

          Map.merge(file, %{
            display: display,
            tree_path: tree_path <> " [#{String.trim(file.status)}]"
          })
        end)

      paths = Enum.map(files, & &1.tree_path)
      selected = List.first(paths)

      # The ASCII component normalizes whitespace around path components.
      # Fall back to a literal list if that would change a file's identity.
      tree =
        if paths != [] and Enum.all?(paths, &literal_path?/1) do
          Art.new(
            "file-tree",
            Map.merge(size(state), %{
              paths: paths,
              walk: false,
              root: "Working tree",
              open: TUI.A2UI.folders(paths),
              cursor: selected
            })
          )
        end

      notice = file_count(files, result.omitted)

      put_in(state.modal, %{
        state.modal
        | files: files,
          tree: tree,
          selected: selected,
          loading?: false,
          notice: notice
      })
    end

    def answer(
          %TUI{session: session, modal: %{kind: :diff, session: session, token: token}} = state,
          {:diff_files, token, {:error, reason}}
        ),
        do: put_in(state.modal, %{state.modal | loading?: false, notice: reason})

    def answer(
          %TUI{session: session, modal: %{kind: :diff, session: session, pending: token}} = state,
          {:diff_preview, token, {:ok, text}}
        ),
        do:
          put_in(state.modal, %{
            state.modal
            | preview: Blocks.rows("```diff\n" <> text <> "\n```", Screen.theme(state)),
              pending: nil
          })

    def answer(
          %TUI{session: session, modal: %{kind: :diff, session: session, pending: token}} = state,
          {:diff_preview, token, {:error, reason}}
        ),
        do: put_in(state.modal, %{state.modal | preview: [{:lmx, reason}], pending: nil})

    def answer(state, _stale), do: state

    defp literal_path?(path),
      do: path |> String.split("/") |> Enum.all?(&(String.trim(&1) == &1))

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(event, state) do
      action = Input.action(event, state)
      {:noreply, act(state, control(action, event))}
    end

    defp control(:edit, %Key{code: "q", modifiers: []}), do: :cancel
    defp control(:edit, %Key{code: "r", modifiers: [], kind: "press"}), do: :refresh
    defp control(:edit, %Key{code: "backspace", modifiers: []}), do: :back

    defp control(:edit, %Key{code: code, modifiers: []}) when code in ["home", "end", " "],
      do: code

    defp control(action, _) when action in [:up, :down, :page_up, :page_down, :left, :right],
      do: Atom.to_string(action)

    defp control(action, _), do: action

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: "down", button: "left"} = event, state),
      do: {:noreply, act(state, View.hit(state, event))}

    def mouse(%Mouse{kind: "scroll_" <> direction}, state) when direction in ["up", "down"],
      do: {:noreply, Enum.reduce(1..3, state, fn _, s -> act(s, direction) end)}

    def mouse(_, state), do: {:noreply, state}

    defp act(state, action) when action in [:cancel, :interrupt], do: Modal.close(state)
    defp act(state, :refresh), do: open(state)

    defp act(%{modal: %{view: :preview} = modal} = state, action)
         when action in [:enter, :tab, :back, "left"],
         do: put_in(state.modal, %{modal | view: :tree, offset: 0, pending: nil, preview: []})

    defp act(%{modal: %{view: :preview}} = state, action) do
      view = View.page(state)
      rows = length(View.patch(state, view))
      last = max(0, rows - view.page)
      offset = min(state.modal.offset, last)
      put_in(state.modal.offset, fallback_index(action, offset, last + 1, view.page))
    end

    defp act(state, action) when action in [:enter, :tab] do
      if View.page(state).visible? do
        case Enum.find(state.modal.files, &(&1.tree_path == state.modal.selected)) do
          nil -> act(state, "enter")
          file -> preview(state, file)
        end
      else
        state
      end
    end

    defp act(state, {:select, index}),
      do: put_in(state.modal.selected, Enum.at(state.modal.files, index).tree_path)

    defp act(state, {:click, _, _} = event), do: move_tree(state, state.modal.tree, event)

    defp act(%{modal: %{tree: tree}} = state, code) when not is_nil(tree) and is_binary(code),
      do: move_tree(state, tree, {:key, code})

    defp act(%{modal: %{files: files}} = state, code) when files != [] and is_binary(code) do
      index = Enum.find_index(files, &(&1.tree_path == state.modal.selected)) || 0
      next = fallback_index(code, index, length(files), View.page(state).page)
      act(state, {:select, next})
    end

    defp act(state, _), do: state

    if Code.ensure_loaded?(Ascii.ExRatatui) do
      defp move_tree(state, tree, event) do
        case Art.event(tree, event) do
          {:ok, tree} ->
            put_in(state.modal, %{state.modal | tree: tree, selected: tree.options.cursor})

          :ignore ->
            state
        end
      end
    else
      defp move_tree(state, _tree, _event), do: state
    end

    defp fallback_index("up", index, _count, _page), do: max(index - 1, 0)
    defp fallback_index("down", index, count, _page), do: min(index + 1, count - 1)
    defp fallback_index("home", _index, _count, _page), do: 0
    defp fallback_index("end", _index, count, _page), do: count - 1
    defp fallback_index("page_up", index, _count, page), do: max(index - page, 0)
    defp fallback_index("page_down", index, count, page), do: min(index + page, count - 1)
    defp fallback_index(_code, index, _count, _page), do: index

    defp file_count([], _omitted), do: "No changes in the working tree"
    defp file_count(files, 0), do: "#{length(files)} files"
    defp file_count(files, omitted), do: "#{length(files)} files · #{omitted} omitted"

    @doc false
    @spec resize(state :: TUI.t()) :: TUI.t()
    def resize(%TUI{modal: %{kind: :diff, tree: tree}} = state) when not is_nil(tree),
      do: put_in(state.modal.tree, Art.update(tree, size(state)))

    def resize(state), do: state

    defp size(state) do
      body = View.page(state).body
      %{rows: max(body.height, 4), cols: max(min(body.width, 200), 12)}
    end

    defp preview(state, file) do
      token = make_ref()

      state =
        put_in(state.modal, %{
          state.modal
          | pending: token,
            view: :preview,
            offset: 0,
            preview: [{:lmx, "Reading patch for #{file.display}…"}]
        })

      request(state, fn environment, cwd ->
        {:diff_preview, token, Diff.preview(environment, cwd, file)}
      end)
    end

    defp request(state, work) do
      app = self()
      environment = state.references.environment || Lemieux.Environment.local()
      cwd = state.references.cwd || "."
      Lifecycle.start_work(state, fn -> send(app, work.(environment, cwd)) end)
      state
    end

    @doc false
    @spec paste(event :: term(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(_event, state), do: {:noreply, state}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), Rect.t()}]
    def render(state, panes), do: View.render(state, panes)

    defp display_path(path),
      do:
        path
        |> String.replace("\\", "\\\\")
        |> String.replace("\n", "\\n")
        |> String.replace("\t", "\\t")
        |> String.replace(~r/[\x00-\x1f\x7f]/, fn character ->
          "\\x" <> Base.encode16(character)
        end)
  end
end
