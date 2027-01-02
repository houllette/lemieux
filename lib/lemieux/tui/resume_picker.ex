if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.ResumePicker do
    @moduledoc "Searches the host's session index and sends the selected durable ID to resume."

    alias ExRatatui.Event.Mouse
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.CLI.SessionIndex
    alias Lemieux.Conversation
    alias Lemieux.TUI
    alias Lemieux.TUI.Effects
    alias Lemieux.TUI.Lifecycle
    alias Lemieux.TUI.Modal
    alias Lemieux.TUI.Responsive
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.Takeover
    alias Lemieux.TUI.Wizard.{Input, Picker, View}

    @shown 9

    @doc false
    @spec open(TUI.t(), :here | :all) :: TUI.t()
    def open(state, scope) do
      picker = %{
        kind: :resume_picker,
        scope: scope,
        query: "",
        index: 0,
        matches: [],
        pending: nil,
        error: nil
      }

      state = %{state | modal: picker} |> load_entries(state.resume.sessions)

      case state.resume.list_all do
        nil ->
          state

        list ->
          app = self()
          ref = make_ref()

          Lifecycle.start_work(state, fn ->
            send(app, {:resume_picker_index, ref, index(list)})
          end)

          put_in(state.modal.pending, ref)
      end
    end

    defp index(list) do
      list.()
    rescue
      _ -> {:error, "could not read the session index"}
    catch
      :exit, _ -> {:error, "session index unavailable"}
    end

    @doc false
    @spec loaded(TUI.t(), reference(), term()) :: TUI.t()
    def loaded(
          %{modal: %{kind: :resume_picker, pending: ref} = picker} = state,
          ref,
          {:ok, sessions}
        ) do
      refreshed = state |> put_in([Access.key!(:modal), :pending], nil) |> load_entries(sessions)

      # Refresh can finish between Down and Enter. Keep the durable ID,
      # even if its position changed. A vanished choice leaves no cursor.
      case Enum.at(picker.matches, picker.index) do
        nil ->
          refreshed

        row ->
          put_in(
            refreshed.modal.index,
            Enum.find_index(refreshed.modal.matches, &(&1.id == row.id))
          )
      end
    end

    def loaded(%{modal: %{kind: :resume_picker, pending: ref}} = state, ref, {:error, reason}) do
      put_in(state.modal, %{state.modal | pending: nil, error: Conversation.describe(reason)})
    end

    def loaded(state, _ref, _result), do: state

    @doc false
    @spec key(ExRatatui.Event.Key.t(), TUI.t()) :: {:noreply, TUI.t()}
    def key(event, state), do: {:noreply, act(state, Input.action(event, state), event)}

    defp act(state, action, _) when action in [:interrupt, :cancel], do: Modal.close(state)
    defp act(state, action, _) when action in [:tab, :back_tab], do: switch_scope(state)
    defp act(state, :enter, _), do: choose(state)
    defp act(state, :up, _), do: move(state, -1)
    defp act(state, :down, _), do: move(state, 1)
    defp act(state, :page_up, _), do: move(state, -geometry(state).page)
    defp act(state, :page_down, _), do: move(state, geometry(state).page)
    defp act(state, {:select, index}, _), do: put_in(state.modal.index, index)

    defp act(state, :edit, %{code: "backspace"}),
      do: filter(state, String.slice(state.modal.query, 0..-2//1))

    defp act(state, :edit, event), do: typed(state, event.code, event.modifiers)
    defp act(state, _, _), do: state

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: "scroll_up"}, state), do: {:noreply, move(state, -3)}
    def mouse(%Mouse{kind: "scroll_down"}, state), do: {:noreply, move(state, 3)}

    def mouse(%Mouse{kind: "down", button: "left"} = event, state),
      do: {:noreply, act(state, View.hit(geometry(state).items, event), nil)}

    def mouse(_, state), do: {:noreply, state}

    @doc false
    @spec paste(ExRatatui.Event.Paste.t(), TUI.t()) :: {:noreply, TUI.t()}
    def paste(%ExRatatui.Event.Paste{content: content}, state) do
      {:noreply, filter(state, state.modal.query <> one_line(content))}
    end

    @doc false
    @spec render(TUI.t(), map()) :: list()
    def render(state, panes), do: Picker.render(view(state, panes), "Resume session")

    defp geometry(state), do: view(state, Screen.panes(state))

    defp view(%{modal: picker} = state, panes) do
      count = length(picker.matches)
      view = Picker.layout(state, panes, min(max(count, 1), @shown), 3, "Resume")
      selected = if picker.index, do: Enum.at(picker.matches, picker.index)
      search = item(view, 1, "Search  #{picker.query}▏", view.look.text)
      choices = choices(picker, view)
      detail = detail(picker, selected, view)
      items = tabs(picker, view) ++ [search] ++ choices ++ [detail]

      count_hint = if selected, do: "#{picker.index + 1}/#{count}"
      hints = [view.close, "#{Input.complete_label(state)} scope", count_hint]
      Picker.finish(view, items, hints, not is_nil(selected))
    end

    defp choices(%{matches: []} = picker, view),
      do: [item(view, 2, empty(picker), view.look.hint)]

    defp choices(picker, view) do
      Picker.choices(view, picker.matches, picker.index, 2, fn row ->
        %{label: if(picker.scope == :here, do: row.here, else: row.all)}
      end)
    end

    defp tabs(picker, view) do
      width = div(view.inner.width, 2)

      for {label, scope, index} <- [{"This folder", :here, 0}, {"All sessions", :all, 1}] do
        active? = scope == picker.scope

        style =
          if active?,
            do: %{view.look.focus | modifiers: [:bold, :underlined]},
            else: view.look.hint

        tab = %Paragraph{text: Responsive.fit(label, width), style: style}
        rect = Takeover.rows(view.inner, 0, 1)
        {if(not active?, do: :tab), tab, %{rect | x: rect.x + width * index, width: width}}
      end
    end

    defp detail(picker, selected, view) do
      {text, look} =
        cond do
          is_nil(picker.index) ->
            {"Selection no longer available · ↑↓ choose again", view.look.warning}

          picker.error ->
            {"Session index unavailable · #{picker.error}", view.look.error}

          selected ->
            {"ID  #{selected.id}", view.look.activity}

          true ->
            {"", view.look.hint}
        end

      item(view, view.inner.height - 2, text, look)
    end

    defp item(view, row, text, style) do
      text = Responsive.fit(Screen.printable(text), view.inner.width)
      {nil, %Paragraph{text: text, style: style}, Takeover.rows(view.inner, row, 1)}
    end

    defp empty(%{pending: ref}) when is_reference(ref), do: "Searching saved sessions…"
    defp empty(%{query: query}) when query != "", do: "No matching sessions"
    defp empty(%{scope: :here}), do: "No previous sessions in this folder"
    defp empty(_picker), do: "No stored sessions"

    defp load_entries(state, sessions) do
      cwd = state.references.cwd
      now = DateTime.utc_now()

      entries =
        sessions
        |> Enum.reject(&(&1.id == state.id))
        |> Enum.uniq_by(& &1.id)
        |> Enum.sort_by(&SessionIndex.activity/1, {:desc, DateTime})
        |> Enum.map(&row(&1, cwd, now))

      state |> put_in([Access.key!(:modal), :entries], entries) |> filter(state.modal.query)
    end

    defp row(session, cwd, now) do
      name = SessionIndex.shorthand(session)
      directory = Screen.printable(session.cwd || "directory unknown")

      details = [
        ago(SessionIndex.activity(session), now),
        one_line(session.preview || ""),
        session.model
      ]

      details = Enum.reject(details, &(&1 in [nil, ""]))

      %{
        id: session.id,
        local?: SessionIndex.same_folder?(session.cwd, cwd),
        here: Screen.printable(Enum.join([name | details], " · ")),
        all: Screen.printable(Enum.join([name, directory | details], " · ")),
        search: String.downcase(Enum.join([session.id, name, directory | details], " "))
      }
    end

    defp ago(~U[1970-01-01 00:00:00Z], _now), do: nil

    defp ago(at, now) do
      seconds = max(DateTime.diff(now, at), 0)

      cond do
        seconds < 60 -> "just now"
        seconds < 3_600 -> "#{div(seconds, 60)}m ago"
        seconds < 86_400 -> "#{div(seconds, 3_600)}h ago"
        seconds < 7 * 86_400 -> "#{div(seconds, 86_400)}d ago"
        true -> Calendar.strftime(at, "%Y-%m-%d")
      end
    end

    defp one_line(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()

    defp switch_scope(state) do
      scope = if state.modal.scope == :here, do: :all, else: :here
      state |> put_in([Access.key!(:modal), :scope], scope) |> filter(state.modal.query)
    end

    defp filter(%{modal: picker} = state, query) do
      needle = query |> String.trim() |> String.downcase()

      matches =
        Enum.filter(picker.entries, fn entry ->
          (entry.local? or picker.scope == :all) and String.contains?(entry.search, needle)
        end)

      put_in(state.modal, %{picker | query: query, index: 0, matches: matches})
    end

    defp move(%{modal: %{index: nil}} = state, _by), do: put_in(state.modal.index, 0)

    defp move(state, by),
      do:
        put_in(
          state.modal.index,
          max(min(state.modal.index + by, length(state.modal.matches) - 1), 0)
        )

    defp typed(state, character, modifiers) do
      if String.length(character) == 1 and Enum.all?(modifiers, &(&1 == "shift")),
        do: filter(state, state.modal.query <> character),
        else: state
    end

    defp choose(%{modal: %{index: nil}} = state), do: state

    defp choose(state) do
      with true <- geometry(state).visible?,
           %{} = row <- Enum.at(state.modal.matches, state.modal.index) do
        Effects.run(Modal.close(state), [{:resume, row.id}]) |> elem(1)
      else
        _ -> state
      end
    end
  end
end
