if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.ToolsPanel do
    @moduledoc """
    Session tool switches in a content-sized tray above the composer.

    The catalog and mutations run outside the UI callback. Replies belong to
    one opening and session, so closing or changing sessions cannot reopen an
    old tray. Catalog visibility is not permission: host command policy and the
    session's tool profile still authorize every change. The session retains its
    durable configuration and model-facing catalog notice; navigation and switch
    receipts are UI state, never chat messages.
    """
    alias ExRatatui.Event.{Key, Mouse}
    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Text.{Line, Span}
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.{Conversation, Session, TUI}
    alias Lemieux.TUI.{Choices, Modal, Responsive, Screen, Takeover, Width, WizardStyle}
    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.Wizard.{Input, Picker, View}

    @doc false
    @spec open(state :: TUI.t()) :: TUI.t()
    def open(state), do: state |> initialize() |> refresh()

    defp initialize(state) do
      state
      |> Map.put(:modal, %{
        kind: :tools,
        session: state.session,
        token: nil,
        selected: nil,
        detail: nil,
        loaded?: false,
        rows: [],
        query: "",
        notice: nil,
        result_notice: nil
      })
      |> rows()
    end

    @doc false
    @spec refresh(state :: TUI.t()) :: TUI.t()
    def refresh(%{modal: %{kind: :tools, token: nil}} = state),
      do: request(state, nil, fn -> {:ok, Session.tool_status(state.session)} end)

    def refresh(state), do: state

    @doc false
    @spec sync(state :: TUI.t()) :: TUI.t()
    def sync(%{modal: %{kind: :tools}} = state), do: rows(state)
    def sync(state), do: state

    defp request(%{session: nil} = state, _notice, _work),
      do: put_in(state.modal.notice, "This session is disconnected.")

    defp request(state, notice, work) do
      app = self()
      session = state.session
      token = make_ref()

      task = fn ->
        result =
          try do
            work.()
          catch
            :exit, _reason -> {:error, :session_disconnected}
          end

        send(app, {:tools_panel_result, session, token, result})
      end

      if state.resume.task_supervisor,
        do: Task.Supervisor.start_child(state.resume.task_supervisor, task),
        else: Task.start(task)

      put_in(state.modal, %{
        state.modal
        | token: token,
          notice: if(notice, do: "Updating tools…"),
          result_notice: notice
      })
    end

    @doc false
    @spec answer(state :: TUI.t(), session :: pid(), token :: reference(), result :: term()) ::
            TUI.t()
    def answer(
          %{session: session, modal: %{kind: :tools, session: session, token: token}} = state,
          session,
          token,
          {:ok, statuses}
        ) do
      state
      |> Choices.put_tool_statuses(statuses)
      |> put_in([Access.key!(:modal), :token], nil)
      |> put_in([Access.key!(:modal), :notice], state.modal.result_notice)
      |> rows()
      |> retain_selection(state.modal)
    end

    def answer(
          %{session: session, modal: %{kind: :tools, session: session, token: token}} = state,
          session,
          token,
          {:error, reason}
        ),
        do:
          put_in(state.modal, %{
            state.modal
            | token: nil,
              notice: describe(reason)
          })

    def answer(state, _session, _token, _result), do: state

    # A refresh may remove the selected tool. A second Enter must not
    # silently switch a different tool, even if it appeared in the same row.
    defp retain_selection(state, %{selected: name, loaded?: true})
         when is_binary(name) and state.modal.selected != name do
      put_in(state.modal, %{
        state.modal
        | selected: nil,
          detail: nil,
          notice: "Choose another tool · #{name} is gone."
      })
    end

    defp retain_selection(state, _), do: put_in(state.modal.loaded?, true)

    defp rows(state) do
      query = String.downcase(state.modal.query)

      rows =
        Choices.tool_statuses(state)
        |> Enum.filter(&String.contains?(String.downcase(&1.name <> " " <> source(&1)), query))
        |> Enum.sort_by(&String.downcase(&1.name))

      selected =
        if Enum.any?(rows, &(&1.name == state.modal.selected)),
          do: state.modal.selected,
          else: List.first(rows) && hd(rows).name

      put_in(state.modal, %{state.modal | rows: rows, selected: selected})
    end

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(event, state) do
      action = control(Input.action(event, state), event)
      {:noreply, act(state, action)}
    end

    defp control(:edit, %Key{code: "r", modifiers: ["ctrl"]}), do: :refresh
    defp control(:edit, %Key{code: " ", modifiers: [], kind: "press"}), do: :space
    defp control(:edit, %Key{code: " ", modifiers: []}), do: :ignore
    defp control(:edit, %Key{code: "home", modifiers: []}), do: :home
    defp control(:edit, %Key{code: "end", modifiers: []}), do: :end
    defp control(:edit, %Key{code: "backspace", modifiers: []}), do: :backspace

    defp control(:edit, %Key{code: code, modifiers: mods}) when mods in [[], ["shift"]],
      do: if(String.length(code) == 1, do: {:filter, code}, else: :ignore)

    defp control(action, _), do: action

    defp act(state, key) when key in [:cancel, :interrupt], do: Modal.close(state)
    defp act(%{modal: %{detail: n}} = state, key) when is_integer(n), do: scroll(state, key)
    defp act(state, :refresh), do: refresh(state)
    defp act(state, key) when key in [:enter, :space], do: toggle(state)

    defp act(%{modal: %{selected: name, token: nil}} = state, :right) when is_binary(name),
      do: put_in(state.modal.detail, 0)

    defp act(state, key) when key in [:up, :down, :page_up, :page_down, :home, :end] do
      page = geometry(state, Screen.panes(state)).list.height
      select(state, distance(key, page, length(state.modal.rows)))
    end

    defp act(state, :backspace), do: filter(state, String.slice(state.modal.query, 0..-2//1))
    defp act(state, {:filter, code}), do: filter(state, state.modal.query <> code)
    defp act(state, _), do: state

    defp distance(:page_down, page, _), do: page
    defp distance(:page_up, page, _), do: -page
    defp distance(:home, _, count), do: -count
    defp distance(:end, _, count), do: count
    defp distance(:up, _, _), do: -1
    defp distance(:down, _, _), do: 1
    defp distance(_, _, _), do: 0

    @doc false
    @spec paste(event :: ExRatatui.Event.Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(%ExRatatui.Event.Paste{content: content}, state),
      do: {:noreply, act(state, {:filter, content})}

    defp filter(state, query),
      do:
        state
        |> put_in([Access.key!(:modal), :query], clean(query) |> String.slice(0, 100))
        |> put_in([Access.key!(:modal), :notice], nil)
        |> rows()

    defp select(state, by) do
      rows = state.modal.rows
      index = Enum.find_index(rows, &(&1.name == state.modal.selected)) || -1
      selected = Enum.at(rows, min(max(index + by, 0), max(length(rows) - 1, 0)))
      put_in(state.modal, %{state.modal | selected: selected && selected.name, notice: nil})
    end

    defp selected(state), do: Enum.find(state.modal.rows, &(&1.name == state.modal.selected))

    defp toggle(%{modal: %{token: token}} = state) when not is_nil(token), do: state

    defp toggle(state) do
      row = selected(state)

      if row && geometry(state, Screen.panes(state)).visible? do
        change(state, [row.name], not row.enabled?)
      else
        state
      end
    end

    @doc false
    @spec change(state :: TUI.t(), names :: [String.t()], enabled? :: boolean()) :: TUI.t()
    def change(%{modal: %{kind: :tools}} = state, names, enabled?),
      do: change_tools(state, names, enabled?)

    def change(state, names, enabled?), do: state |> initialize() |> change_tools(names, enabled?)

    defp change_tools(state, names, enabled?) do
      action = if enabled?, do: :enable_tools, else: :disable_tools

      case decision(state, names, enabled?) do
        :allow ->
          notice =
            "#{Enum.join(names, ", ")} #{if enabled?, do: "activated", else: "deactivated"}."

          request(state, notice, fn ->
            set_access(state.session, action, names)
          end)

        {:deny, reason} ->
          put_in(state.modal.notice, reason)
      end
    end

    defp set_access(session, action, names) do
      with {:ok, _names} <- apply(Session, action, [session, names]),
           do: {:ok, Session.tool_status(session)}
    end

    defp decision(%{conversation: %{busy?: true}}, _names, _enabled?),
      do: {:deny, "Wait for the current turn before changing tools."}

    defp decision(state, names, enabled?) do
      if enabled? and
           Enum.any?(
             Choices.tool_statuses(state),
             &(&1.name in names and not Map.get(&1, :allowed?, true))
           ),
         do: {:deny, "Unavailable under this host profile."},
         else: command_decision(state, names, enabled?)
    end

    defp command_decision(state, names, enabled?) do
      policy = Choices.command_policy(state)

      with :allow <- Conversation.command_decision(policy, :tools_status),
           do:
             Conversation.command_decision(
               policy,
               {if(enabled?, do: :enable_tools, else: :disable_tools), names}
             )
    end

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: kind}, %{modal: %{detail: n}} = state)
        when is_integer(n) and kind in ["scroll_up", "scroll_down"],
        do: {:noreply, scroll(state, if(kind == "scroll_up", do: :up, else: :down))}

    def mouse(%Mouse{kind: "down", button: "left"} = event, %{modal: %{detail: n}} = state)
        when is_integer(n) do
      view = details(state, Screen.panes(state))
      {:noreply, scroll(state, View.hit(view.items, event))}
    end

    def mouse(%Mouse{kind: kind}, state) when kind in ["scroll_up", "scroll_down"],
      do: {:noreply, select(state, if(kind == "scroll_up", do: -3, else: 3))}

    def mouse(%Mouse{kind: "down", button: "left"} = event, state) do
      g = geometry(state, Screen.panes(state))

      state =
        cond do
          not g.visible? ->
            state

          Takeover.inside?(event, g.button) ->
            toggle(state)

          Takeover.inside?(event, g.detail) ->
            act(state, :right)

          Takeover.inside?(event, g.list) ->
            row = Enum.at(state.modal.rows, g.start + event.y - g.list.y)

            if row,
              do: put_in(state.modal, %{state.modal | selected: row.name, notice: nil}),
              else: state

          true ->
            state
        end

      {:noreply, state}
    end

    def mouse(_event, state), do: {:noreply, state}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), Rect.t()}]
    def render(%{modal: %{detail: n}} = state, panes) when is_integer(n),
      do: state |> details(panes) |> Picker.render("Tool details")

    def render(state, panes) do
      g = geometry(state, panes)
      look = WizardStyle.for_state(state)

      if g.visible? do
        catalog(state, g, look)
      else
        View.render(g.area, " Tools ", look, [
          {nil,
           %Paragraph{
             text: "Enlarge to see the selected tool · #{Input.dismiss_label(state)} close",
             wrap: true,
             style: look.warning
           }, g.inner}
        ])
      end
    end

    defp scroll(state, key) when key in [:enter, :left], do: put_in(state.modal.detail, nil)

    defp scroll(state, key) do
      view = details(state, Screen.panes(state))
      by = distance(key, view.page, view.last)
      put_in(state.modal.detail, min(max(view.top + by, 0), view.last))
    end

    defp details(state, panes) do
      row = selected(state)
      {status, colour} = status(row, Screen.theme(state))
      view = Picker.layout(state, panes, 100, 0, "Back")

      lines =
        [
          {row.name, view.look.focus},
          {"#{status} · #{source(row)}", %Style{fg: colour}},
          {boundary(state, row), view.look.activity},
          {"", view.look.text},
          {Map.get(row, :description, ""), view.look.text}
        ]
        |> Enum.flat_map(fn {value, style} ->
          Wrap.wrap([{clean(value), style}], max(view.inner.width, 1))
        end)

      last = max(length(lines) - view.page, 0)
      top = min(state.modal.detail, last)
      body = Takeover.rows(view.inner, 0, view.page)
      text = %Paragraph{text: Enum.slice(lines, top, view.page), wrap: false}
      pages = if last > 0, do: "#{top + 1}/#{length(lines)}"
      hints = [view.close, "← List", pages, if(pages, do: "↑↓ Scroll")]

      view
      |> Picker.finish([{nil, text, body}], hints, true)
      |> Map.merge(%{top: top, last: last})
    end

    defp catalog(state, g, look) do
      theme = Screen.theme(state)

      rows =
        state.modal.rows
        |> Enum.slice(g.start, g.list.height)
        |> Enum.map(&tool_line(&1, state.modal.selected, theme, g.list.width))

      rows = if rows == [], do: [text(empty(state), theme.text.muted)], else: rows
      row = selected(state)
      description = description(row, g.detail, look.text)
      notice = state.modal.notice || tool_notice(state, row, g.notice.width)

      hints = [
        if(row, do: "→ Details"),
        "#{Input.dismiss_label(state)} close",
        "↑↓ Select",
        "Space toggle",
        "Ctrl-R refresh"
      ]

      Takeover.frame(g.area, WizardStyle.block(" Tools · #{length(state.modal.rows)} ", look)) ++
        [
          {WizardStyle.field(
             "Filter: ",
             state.modal.query,
             g.filter.width,
             look.prompt,
             look.text
           ), g.filter},
          {%Paragraph{text: rows, wrap: false}, g.list},
          {%Paragraph{text: description, wrap: false}, g.detail},
          {%Paragraph{text: Responsive.fit(clean(notice), g.notice.width), style: look.activity},
           g.notice},
          {%Paragraph{text: g.label, style: look.primary}, g.button},
          {%Paragraph{text: Responsive.hints(hints, g.help.width), style: look.hint}, g.help}
        ]
    end

    defp description(nil, _, _), do: []

    defp description(row, area, style) do
      row
      |> Map.get(:description, "")
      |> String.slice(0, 512)
      |> clean()
      |> String.split(~r/(?<=[.!?])\s+/, parts: 2)
      |> hd()
      |> then(&Wrap.wrap([{&1, style}], area.width))
      |> Enum.split(area.height)
      |> preview(area.width, style)
    end

    defp preview({shown, []}, _, _), do: shown

    defp preview({shown, _more}, width, style) do
      List.update_at(shown, -1, fn line ->
        content = Enum.map_join(line.spans, & &1.content)
        text(Responsive.fit(content <> "…", width), style.fg)
      end)
    end

    defp status(row, theme) do
      cond do
        not Map.get(row, :allowed?, true) -> {"⊘ Unavailable", theme.children.warn}
        row.enabled? and is_integer(row[:deferred_until]) -> {"◷ Deferred", theme.children.warn}
        row.enabled? -> {"✓ Active", theme.children.ok}
        true -> {"○ Inactive", theme.text.muted}
      end
    end

    defp tool_line(row, selected, theme, width) do
      {label, colour} = status(row, theme)
      name = clean(row.name)
      room = max(width - 2, 0)
      status = " · #{label}"
      source = " · #{clean(source(row))}"
      available = room - Width.of(name)
      compact = " · " <> String.first(label)
      flag = if Width.of(status) <= available, do: status, else: compact

      %Line{
        style: %Style{bg: if(row.name == selected, do: theme.blocks.code_bg)},
        spans: [
          %Span{
            content: if(row.name == selected, do: "› ", else: "  "),
            style: %Style{fg: theme.voices.you}
          },
          %Span{
            content: Responsive.fit(name, room),
            style: %Style{
              fg: theme.children.name,
              modifiers: if(row.name == selected, do: [:bold], else: [])
            }
          },
          %Span{
            content: if(Width.of(flag) <= available, do: flag, else: ""),
            style: %Style{fg: colour}
          },
          %Span{
            content: if(Width.of(flag <> source) <= available, do: source, else: ""),
            style: %Style{fg: theme.text.muted}
          }
        ]
      }
    end

    defp source(%{source: {:mcp, server}}), do: "MCP #{server}"
    defp source(_row), do: "Local"
    defp text(value, colour), do: %Line{spans: [%Span{content: value, style: %Style{fg: colour}}]}
    defp empty(%{modal: %{token: token}}) when not is_nil(token), do: "Loading tools…"
    defp empty(%{modal: %{query: ""}}), do: "No tools available."
    defp empty(_state), do: "No matching tools."
    defp boundary(%{modal: %{query: "browser" <> _}} = state, nil), do: browser_hint(state, "")
    defp boundary(_state, nil), do: ""

    defp boundary(state, row) do
      case decision(state, [row.name], not row.enabled?) do
        :allow -> tool_hint(state, row.name)
        {:deny, reason} -> reason
      end
    end

    @boundary "Changes affect future requests. Session permissions still apply."
    defp tool_notice(state, row, width) do
      case boundary(state, row) do
        @boundary when width < 32 -> "Permissions still apply."
        @boundary when width < 63 -> "Session permissions still apply."
        message -> message
      end
    end

    defp tool_hint(state, "browser_" <> _), do: browser_hint(state, @boundary)
    defp tool_hint(_state, _name), do: @boundary

    defp browser_hint(state, fallback) do
      if state.tool_choices.browser &&
           Conversation.command_decision(Choices.command_policy(state), :browser_settings) ==
             :allow &&
           Conversation.Command.find(state.conversation.commands, "browser") ==
             Conversation.Command.Browser,
         do: "Use /browser for engine, access and limits.",
         else: fallback
    end

    defp button_label(_state, nil), do: ""
    defp button_label(%{modal: %{token: token}}, _row) when not is_nil(token), do: "Updating…"

    defp button_label(state, row) do
      case decision(state, [row.name], not row.enabled?) do
        :allow ->
          "[#{Input.submit_label(state)} #{if row.enabled?, do: "Deactivate", else: "Activate"}]"

        {:deny, _reason} ->
          "[Toggle unavailable]"
      end
    end

    defp geometry(state, panes) do
      rows = min(length(state.modal.rows), 10) + 9
      area = View.tray(panes, rows, min(rows, 11))
      inner = Takeover.tray_inner(area)

      label = button_label(state, selected(state))
      button = Takeover.rows(inner, inner.height - 2, 1)
      list_height = min(max(length(state.modal.rows), 1), max(inner.height - 6, 0))
      index = Enum.find_index(state.modal.rows, &(&1.name == state.modal.selected)) || 0
      start = max(min(index - div(list_height, 2), length(state.modal.rows) - list_height), 0)

      %{
        area: area,
        inner: inner,
        visible?:
          list_height > 0 and Width.of(label) <= inner.width and
            inner.width >= max(Width.of(state.modal.selected || "") + 2, 20),
        filter: Takeover.rows(inner, 0, 1),
        list: Takeover.rows(inner, 1, list_height),
        start: start,
        detail: Takeover.rows(inner, 1 + list_height, 2),
        notice: Takeover.rows(inner, inner.height - 3, 1),
        button: %{button | width: min(button.width, Width.of(label))},
        label: label,
        help: Takeover.rows(inner, inner.height - 1, 1)
      }
    end

    defp clean(value), do: String.replace(value, ~r/[\x00-\x1f\x7f]/u, " ")
    defp describe(:busy), do: "Wait for the current turn before changing tools."
    defp describe(:session_disconnected), do: "This session is disconnected."
    defp describe(reason), do: "Could not change tools: #{Conversation.describe(reason)}"
  end
end
