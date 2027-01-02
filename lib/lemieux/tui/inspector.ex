if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Inspector do
    @moduledoc """
    A local, searchable set of sections with focused details and an optional
    composer shortcut. Browsing or copying never sends the item to the model.
    The filter belongs to the panel, leaving the native editor and its undo
    history alone. Only an explicit fill can replace an empty composer.
    """
    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias Lemieux.TUI
    alias Lemieux.TUI.{CommandPreview, Composer, Editor, Flash, Lifecycle, Modal, Screen}
    alias Lemieux.TUI.Inspector.View
    alias Lemieux.TUI.Wizard.Input

    @doc "Reserve a dismissible panel while a read finishes off the input loop."
    @spec waiting(state :: TUI.t(), title :: String.t(), message :: String.t(), token :: term()) ::
            TUI.t()
    def waiting(state, title, message, token) do
      modal = %{
        kind: :inspector,
        title: title,
        loading: message,
        token: token,
        origin: {state.session, state.id}
      }

      %{state | modal: modal}
    end

    @doc "A late result cannot open over a newer panel or a different session."
    @spec waiting?(state :: TUI.t(), token :: term()) :: boolean()
    def waiting?(
          %{
            session: session,
            id: id,
            modal: %{kind: :inspector, loading: _, token: token, origin: {session, id}}
          },
          token
        ),
        do: true

    def waiting?(_, _), do: false

    @doc "Open at the first useful row. Empty sections have no tab."
    @spec open(
            state :: TUI.t(),
            title :: String.t(),
            sections :: [{String.t(), [map()]}],
            opts :: keyword()
          ) :: TUI.t()
    def open(state, title, sections, opts \\ []) do
      case Enum.reject(sections, fn {_, rows} -> rows == [] end) do
        [] -> empty(state)
        available -> mount(state, title, available, opts)
      end
    end

    defp empty(%{modal: %{kind: :inspector, loading: _}} = state), do: empty(Modal.close(state))
    defp empty(state), do: Flash.show(state, "No options available in this session.")

    defp mount(state, title, [{first, _} | _] = sections, opts) do
      {tab, _} = List.keyfind(sections, opts[:tab], 0, {first, nil})

      modal = %{
        kind: :inspector,
        compact?: Keyword.get(opts, :compact?, false),
        origin: {state.session, state.id},
        title: title,
        sections: sections,
        tab: tab,
        copy_ref: nil,
        index: 0,
        offset: 0,
        query: "",
        rows: [],
        detail?: false,
        notice: nil
      }

      %{state | modal: filtered(modal, Keyword.get(opts, :query, ""))}
    end

    defp filter(state, query), do: %{state | modal: filtered(state.modal, query)}

    defp filtered(m, query) do
      query = query |> String.replace(~r/[[:cntrl:]]/u, " ") |> String.slice(0, 120)
      search = query |> String.trim() |> String.downcase()
      {_, entries} = List.keyfind(m.sections, m.tab, 0)
      rows = filter_rows(entries, search)

      %{
        m
        | query: query,
          rows: rows,
          index: 0,
          offset: 0,
          detail?: false,
          notice: nil,
          copy_ref: nil
      }
    end

    defp filter_rows(entries, ""), do: entries

    defp filter_rows(entries, query) do
      {exact, others} =
        Enum.split_with(entries, fn row ->
          String.trim_leading(String.downcase(row.label), "/") == query or
            query in Map.get(row, :aliases, [])
        end)

      matches =
        Enum.filter(others, fn row ->
          text =
            [row.label, row.summary, row[:search] | Map.get(row, :aliases, [])]
            |> Enum.join(" ")
            |> String.downcase()

          String.contains?(text, query)
        end)

      if exact == [], do: matches, else: exact
    end

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(event, %{modal: %{loading: _}} = state) do
      if Input.action(event, state) in [:cancel, :interrupt],
        do: {:noreply, Modal.close(state)},
        else: {:noreply, state}
    end

    def key(%Key{code: "u", modifiers: ["ctrl"]}, state), do: {:noreply, filter(state, "")}

    def key(%Key{code: "backspace", modifiers: []}, state),
      do: {:noreply, filter(state, String.slice(state.modal.query, 0..-2//1))}

    def key(%Key{code: "c", modifiers: mods, kind: "press"}, state)
        when mods in [["ctrl", "shift"], ["shift", "ctrl"]], do: {:noreply, copy(state)}

    def key(event, state) do
      action = Input.action(event, state)
      {:noreply, act(action, state, event)}
    end

    defp act(key, state, _) when key in [:cancel, :interrupt], do: Modal.close(state)
    defp act(:tab, state, _), do: cycle(state, 1)
    defp act(:back_tab, state, _), do: cycle(state, -1)
    defp act(:left, state, _), do: focus(state, false)
    defp act(:right, state, _), do: focus(state, true)
    defp act(:up, state, _), do: move(state, -1, :row)
    defp act(:down, state, _), do: move(state, 1, :row)
    defp act(:page_up, state, _), do: move(state, -1, :page)
    defp act(:page_down, state, _), do: move(state, 1, :page)
    defp act(:enter, state, _), do: apply_action(state, geometry(state).action)

    defp act(:edit, state, %Key{code: code, modifiers: []}) when code in ["home", "end"] do
      view = geometry(state)
      last = if view.scrolling?, do: view.last, else: length(state.modal.rows) - 1
      index = if code == "home", do: 0, else: max(0, last)
      if view.scrolling?, do: put_in(state.modal.offset, index), else: select(state, index)
    end

    defp act(:edit, state, %Key{code: text, modifiers: mods}) when mods in [[], ["shift"]] do
      if String.length(text) == 1, do: filter(state, state.modal.query <> text), else: state
    end

    defp act(_, state, _), do: state

    defp cycle(%{modal: m} = state, by) do
      tabs = Enum.map(m.sections, &elem(&1, 0))
      index = Enum.find_index(tabs, &(&1 == m.tab))
      select_tab(state, Enum.at(tabs, Integer.mod(index + by, length(tabs))))
    end

    defp select_tab(state, tab), do: filter(put_in(state.modal.tab, tab), "")
    defp focus(%{modal: m} = state, value), do: %{state | modal: %{m | detail?: value, offset: 0}}

    defp select(%{modal: m} = state, index),
      do: %{
        state
        | modal: %{m | index: index, offset: 0, detail?: false, notice: nil, copy_ref: nil}
      }

    defp move(%{modal: m} = state, by, unit) do
      view = geometry(state)
      delta = if unit == :page, do: by * view.page, else: by

      if view.scrolling?,
        do: put_in(state.modal.offset, clamp(view.offset + delta, view.last)),
        else: select(state, clamp(m.index + delta, length(m.rows) - 1))
    end

    defp clamp(value, last), do: max(min(value, last), 0)

    defp apply_action(state, :details), do: focus(state, true)
    defp apply_action(state, :back), do: focus(state, false)
    defp apply_action(state, :copy), do: copy(state)
    defp apply_action(state, :more), do: move(state, 1, :page)
    defp apply_action(state, {:run, {effect, _label}}), do: CommandPreview.confirm(state, effect)

    defp apply_action(
           %{session: session, id: id, modal: %{origin: {session, id}}} = state,
           {:fill, text}
         ) do
      if Composer.typed_value(state) == "" do
        :ok = Editor.replace(state.input, text)
        state |> Modal.close() |> Composer.edited() |> Composer.reveal_cursor()
      else
        Flash.show(state, "Close this panel and finish the current draft first.")
      end
    end

    defp apply_action(state, _), do: state

    # Copying can outlive a row or tab. Ignore a second press until the
    # writer replies and discard its notice when the selection has changed.
    defp copy(%{modal: %{copy_ref: ref}} = state) when is_reference(ref), do: state

    defp copy(state) do
      entry = Enum.at(state.modal.rows, state.modal.index)
      writer = state.terminal.clipboard

      if entry && entry[:copy] && is_function(writer, 1) do
        app = self()
        token = make_ref()
        text = entry.copy

        Lifecycle.start_work(state, fn -> send(app, {:inspector_copied, token, writer.(text)}) end)

        put_in(state.modal, %{state.modal | copy_ref: token, notice: "Copying…"})
      else
        put_in(state.modal.notice, "No copy available here")
      end
    end

    @doc false
    @spec copied(state :: TUI.t(), token :: reference(), result :: term()) :: TUI.t()
    def copied(
          %{
            session: session,
            id: id,
            modal: %{kind: :inspector, copy_ref: token, origin: {session, id}} = m
          } = state,
          token,
          result
        )
        when is_reference(token) do
      notice = if result == :ok, do: "Copied", else: "Could not copy to this terminal"
      %{state | modal: %{m | copy_ref: nil, notice: notice}}
    end

    def copied(state, _, _), do: state

    @doc false
    @spec paste(event :: Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(_, %{modal: %{loading: _}} = state), do: {:noreply, state}

    def paste(%Paste{content: text}, state),
      do: {:noreply, filter(state, state.modal.query <> text)}

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(_, %{modal: %{loading: _}} = state), do: {:noreply, state}
    def mouse(%Mouse{kind: "scroll_up"}, state), do: {:noreply, move(state, -3, :row)}
    def mouse(%Mouse{kind: "scroll_down"}, state), do: {:noreply, move(state, 3, :row)}

    def mouse(%Mouse{kind: "down", button: "left"} = event, state) do
      case View.hit(geometry(state), event) do
        {:row, index} -> {:noreply, select(state, index)}
        {:tab, tab} -> {:noreply, select_tab(state, tab)}
        action -> {:noreply, apply_action(state, action)}
      end
    end

    def mouse(_, state), do: {:noreply, state}

    defp geometry(state), do: View.build(state, Screen.panes(state))

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    def render(state, panes), do: state |> View.build(panes) |> View.render()
  end
end
