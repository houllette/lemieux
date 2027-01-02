if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.MCPPanel.Servers do
    @moduledoc """
    Allocate the action bar and notice before selecting visible server rows.
    Paths in a deletion prompt are literal. Never collapse embedded spaces
    or let the last line disappear behind a button.
    """
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.Conversation.Messages
    alias Lemieux.TUI
    alias Lemieux.TUI.{Responsive, RichText, Screen, Takeover, WizardStyle}
    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.Wizard.{Input, View}

    @doc "Measure the current server list and review using the active submit binding."
    @spec current(state :: TUI.t()) :: map()
    def current(state) do
      layout(
        state.tools.mcp_flow,
        Screen.panes(state),
        WizardStyle.for_state(state),
        Input.submit_label(state)
      )
    end

    @doc "Allow keyboard shortcuts for the same controls that can be clicked."
    @spec enabled?(state :: TUI.t(), action :: atom()) :: boolean()
    def enabled?(state, action),
      do: Enum.any?(current(state).items, &match?({^action, _, _}, &1))

    @doc "Reserve space for the server actions before paging the list or confirmation."
    @spec layout(flow :: map(), panes :: map(), look :: WizardStyle.t(), key :: String.t()) ::
            map()
    def layout(flow, panes, look, key) do
      area = Takeover.area(panes, min(max(length(flow.statuses) + 10, 12), 21))
      inner = Takeover.tray_inner(area)
      actions = buttons(flow, key)
      height = View.button_height(actions, inner.width)
      available = inner.height - height

      if inner.width >= 21 and available >= 3 do
        list(flow, area, inner, available, actions, look)
      else
        note = %Paragraph{text: "Enlarge · Esc close", style: look.warning}

        %{
          area: area,
          page: 0,
          last: 0,
          items: [{nil, note, inner}]
        }
      end
    end

    defp list(flow, area, inner, height, actions, look) do
      server = Enum.at(flow.statuses, flow.selected)
      lines = notices(flow, server, inner.width, look)
      {notice, size, offset, last} = notice(flow, inner, height, lines, look)
      page = height - size
      rows = rows(flow, inner, page, look)
      footer = footer(actions, inner, height, look, offset == last)

      %{
        area: area,
        page: page,
        offset: offset,
        last: last,
        step: max(size - 1, 1),
        items: rows ++ notice ++ footer
      }
    end

    defp rows(%{statuses: []}, inner, page, look) do
      empty = %Paragraph{text: "No MCP servers configured.", style: look.text, wrap: true}
      [{nil, empty, Takeover.rows(inner, 0, page)}]
    end

    defp rows(flow, inner, page, look) do
      flow.statuses
      |> View.visible(flow.selected, page)
      |> Enum.with_index()
      |> Enum.map(fn {{server, index}, y} ->
        {marker, style} = WizardStyle.selection(flow.selected == index, look)
        label = marker <> Responsive.fit_tail(Screen.printable(server.name), inner.width - 2)
        tools = Messages.plural(server.tool_count, "tool")
        text = "  ·  #{server.transport}  ·  #{server.tool_count} #{tools}" <> condition(server)
        row = WizardStyle.field(label, text, inner.width, style, look.hint)
        {{:server, index}, row, Takeover.rows(inner, y, 1)}
      end)
    end

    defp notices(flow, server, width, look) do
      if confirming?(flow) do
        RichText.literal(Screen.printable_lines(flow.notice), width, look.warning)
      else
        summary = description(flow.notice, width, look.activity)
        summary ++ description(detail(server, flow.notice || ""), width, look.warning)
      end
    end

    defp detail(%{error: error} = server, notice) when is_binary(error) do
      unless String.contains?(notice, error), do: status(server)
    end

    defp detail(%{enabled?: false} = server, notice) do
      unless String.contains?(notice, "#{server.name} is off for this session."),
        do: status(server)
    end

    defp detail(server, _), do: status(server)

    defp description(nil, _, _), do: []

    defp description(text, width, style),
      do: Wrap.field({"", style}, {Screen.printable_lines(text), style}, width)

    defp notice(_, _, _, [], _), do: {[], 0, 0, 0}

    defp notice(flow, inner, height, lines, look) do
      paging? = length(lines) > height - 1
      limit = if paging?, do: height - 2, else: height - 1
      count = min(length(lines), limit)
      last = length(lines) - count
      top = min(flow.notice_offset, last)
      size = count + if(paging?, do: 1, else: 0)
      text = %Paragraph{text: Enum.slice(lines, top, count), wrap: false}
      body = {nil, text, Takeover.rows(inner, height - size, count)}

      if paging? do
        counter = Responsive.fit("#{top + count}/#{length(lines)}", inner.width - 14)
        controls = [{:page_up, "[PgUp]"}, {:page_down, "[PgDn]"}, {nil, counter}]
        pager = footer(controls, inner, height - 1, look, true)
        {[body | pager], size, top, last}
      else
        {[body], size, top, last}
      end
    end

    defp buttons(%{busy?: true}, _), do: []

    defp buttons(%{confirm_remove: name}, _) when not is_nil(name),
      do: [remove: "[d Remove]", cancel: "[Esc Back]"]

    defp buttons(%{confirm_delete: pair}, _) when not is_nil(pair),
      do: [delete: "[⇧D Delete]", cancel: "[Esc Back]"]

    defp buttons(%{statuses: []}, _), do: [add: "[a Add server]", cancel: "[Esc Close]"]

    defp buttons(_, key),
      do: [
        enter: "[#{key} Tools]",
        add: "[a Add]",
        toggle: "[o On/off]",
        reconnect: "[r Reconnect]",
        remove: "[d Remove]",
        delete: "[⇧D Delete]",
        cancel: "[Esc]"
      ]

    defp footer(actions, inner, height, look, ready?) do
      # Keep the hit boxes stable while paging. A second click on PgDn
      # must never land on a newly enabled destructive action.
      for {action, label, rect} <- View.place_buttons(actions, inner, height),
          ready? or action not in [:remove, :delete] do
        {action, %Paragraph{text: label, style: style(action, look)}, rect}
      end
    end

    defp style(nil, look), do: look.hint
    defp style(:enter, look), do: look.primary
    defp style(action, look) when action in [:remove, :delete], do: look.warning
    defp style(_, look), do: look.activity

    @doc "Whether the panel is reviewing a removal from the session or saved configuration."
    @spec confirming?(flow :: map()) :: boolean()
    def confirming?(flow), do: not is_nil(flow.confirm_delete) or not is_nil(flow.confirm_remove)

    defp condition(%{status: :connecting}), do: " · connecting…"
    defp condition(%{status: :needs_auth}), do: " · needs sign-in (r)"
    defp condition(%{status: :failed}), do: " · failed"
    defp condition(%{enabled?: false}), do: " · off"
    defp condition(%{error: error}) when is_binary(error), do: " · error"
    defp condition(_), do: ""

    defp status(%{enabled?: false}), do: "Off for this session"

    defp status(%{status: :needs_auth}),
      do: "Waiting for you to sign in. Press r to open the authorization page."

    defp status(%{error: error}) when is_binary(error), do: "Connection error: #{error}"
    defp status(_), do: nil
  end
end
