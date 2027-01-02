if Code.ensure_loaded?(ExRatatui.Layout.Rect) do
  defmodule Lemieux.TUI.MCPPanel do
    @moduledoc "Draws the compact MCP server list and selected server details."

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Text.Line
    alias ExRatatui.Text.Span
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.TUI.MCPPanel.Servers
    alias Lemieux.TUI.{Responsive, RichText, Screen, Takeover}
    alias Lemieux.TUI.Theme
    alias Lemieux.TUI.Window
    alias Lemieux.TUI.Wizard.{Input, View}
    alias Lemieux.TUI.WizardStyle

    @doc "Draws the server panel above the transcript and input."
    @spec render(flow :: map(), panes :: map(), accent :: term(), theme :: Theme.t()) :: [
            {term(), Rect.t()}
          ]
    def render(flow, panes, accent, theme \\ Theme.default())

    def render(%{mode: mode} = flow, panes, accent, theme) when mode in [:tools, :tool] do
      look = WizardStyle.new(theme, accent)
      {area, items} = inspector(flow, panes, look, flow[:submit_label] || "Enter")
      View.render(area, " MCP · #{Screen.printable(flow.inspection_name)} ", look, items)
    end

    def render(flow, panes, accent, theme) do
      look = WizardStyle.new(theme, accent)
      view = Servers.layout(flow, panes, look, flow[:submit_label] || "Enter")
      count = length(flow.statuses)
      position = if count > 1, do: " · #{flow.selected + 1}/#{count}", else: ""
      View.render(view.area, " MCP servers#{position} ", look, view.items)
    end

    @doc false
    @spec describe_tool(tool :: map()) :: String.t()
    def describe_tool(tool) do
      [
        "MCP name: #{tool.name}",
        "Model name: #{tool.model_name}",
        "Availability: #{tool.reason || "enabled"}",
        "",
        tool.description,
        "",
        "Input schema:",
        IO.iodata_to_binary(:json.format(tool.input_schema))
      ]
      |> Enum.join("\n")
    end

    defp geometry(panes) do
      area = Takeover.area(panes, 24)
      inner = Takeover.tray_inner(area)
      body = Takeover.rows(inner, 0, max(inner.height - 1, 0))
      {area, body, Takeover.rows(inner, body.height, 1)}
    end

    @doc false
    @spec visible?(panes :: map()) :: boolean()
    def visible?(panes) do
      {_, body, _} = geometry(panes)
      body.width >= 20 and body.height > 0
    end

    @doc false
    @spec page(panes :: map()) :: pos_integer()
    def page(panes), do: max(1, elem(geometry(panes), 1).height)

    @doc false
    @spec hit(state :: Lemieux.TUI.t(), event :: map()) :: term()
    def hit(state, event) do
      {_, items} =
        inspector(
          state.tools.mcp_flow,
          Screen.panes(state),
          WizardStyle.for_state(state),
          Input.submit_label(state)
        )

      View.hit(items, event)
    end

    defp inspector(flow, panes, look, key) do
      {area, body, footer} = geometry(panes)

      if visible?(panes) do
        rows = inspection_rows(flow, body.width, look.focus)
        offset = offset(flow, rows, body.height)

        items =
          rows
          |> Enum.slice(offset, body.height)
          |> Enum.with_index()
          |> Enum.map(fn {{action, line}, y} ->
            {action, %Paragraph{text: [line]}, Takeover.rows(body, y, 1)}
          end)

        {area, items ++ controls(flow, footer, look, key)}
      else
        {area, [{nil, %Paragraph{text: "Enlarge · Esc close", style: look.warning}, body}]}
      end
    end

    defp controls(flow, footer, look, key) do
      buttons =
        if flow.mode == :tools and match?(%{tools: [_ | _]}, flow.inspection),
          do: [enter: "[#{key} Inspect]", cancel: "[Esc Servers]"],
          else: [cancel: "[Esc Back]"]

      for {action, label, rect} <- View.place_buttons(buttons, footer, 0) do
        {action, %Paragraph{text: label, style: look.primary}, rect}
      end
    end

    @doc false
    @spec scroll(flow :: map(), panes :: map(), by :: integer()) :: map()
    def scroll(flow, panes, by) do
      {_, body, _} = geometry(panes)
      count = length(inspection_rows(flow, max(body.width, 1), %Style{}))
      last = max(count - body.height, 0)
      offset = min(max(min(flow.detail_scroll, last) + by, 0), last)
      %{flow | detail_scroll: offset}
    end

    defp offset(flow, rows, height) do
      case Enum.find_index(rows, fn {action, _} -> action == {:tool, flow.tool_selected} end) do
        nil -> min(flow.detail_scroll, max(length(rows) - height, 0))
        index -> max(index - height + 1, 0)
      end
    end

    defp inspection_rows(%{inspection: nil}, width, _style),
      do: text_rows("Loading cached tool catalog…", width)

    defp inspection_rows(%{mode: :tool} = flow, width, _style) do
      case Enum.at(flow.inspection.tools, flow.tool_selected) do
        nil ->
          text_rows("Tool no longer available. Esc returns to tools.", width)

        tool ->
          tool.detail_text
          |> String.split("\n")
          |> Enum.flat_map(&RichText.literal(Screen.printable(&1), width, %Style{}))
          |> Enum.map(&{nil, &1})
      end
    end

    defp inspection_rows(flow, width, focus) do
      inspection = flow.inspection
      header = text_rows("#{flow.inspection_name} · #{inspection.server.status}", width)

      tools =
        for {tool, index} <- Enum.with_index(inspection.tools) do
          selected? = flow.tool_selected == index
          marker = if selected?, do: "› ", else: "  "
          name = Responsive.fit_tail(Screen.printable(tool.name), width - 2)
          text = marker <> name <> " · " <> Screen.printable(tool.reason || "enabled")
          style = if selected?, do: focus, else: %Style{}
          {{:tool, index}, Line.new([Span.new(Responsive.fit(text, width), style: style)])}
        end

      empty = if tools == [], do: text_rows(empty_reason(inspection.server), width), else: []
      notices = Enum.flat_map(inspection.notices, &text_rows(&1, width))
      requests = Enum.flat_map(stdio_activity(inspection[:stdio]), &text_rows(&1, width))
      header ++ requests ++ tools ++ empty ++ notices
    end

    defp stdio_activity(nil), do: []

    defp stdio_activity(stdio) do
      pending = Enum.find(stdio.pending, & &1.tool?)
      recent = Enum.find(stdio.recent, &(&1.tool? and &1.phase in [:timed_out, :cancelled]))
      Enum.reject([pending_request(pending), recent_request(recent)], &is_nil/1)
    end

    defp pending_request(nil), do: nil

    defp pending_request(request) do
      phase =
        if request.progress_count > 0,
          do: "awaiting reply after progress",
          else: "awaiting reply or progress"

      "Request #{request.request_id} · #{phase} · #{duration(request.silence_ms)} silent " <>
        "of #{duration(request.timeout_ms)} · /cancel stops the turn"
    end

    defp recent_request(nil), do: nil

    defp recent_request(request) do
      phase = if request.phase == :timed_out, do: "timed out", else: "cancelled"
      late = if request.late_response?, do: " · reply arrived afterwards", else: ""
      "Request #{request.request_id} · #{phase}#{late}"
    end

    defp duration(ms) when ms >= 1_000, do: "#{div(ms, 1_000)}s"
    defp duration(ms), do: "#{ms}ms"

    defp empty_reason(%{status: :connecting}),
      do: "Discovery is still connecting. Esc returns to servers; reopen after it settles."

    defp empty_reason(%{status: :disabled}),
      do: "This server is disabled for the session. Esc returns to server management."

    defp empty_reason(%{status: :needs_auth}),
      do: "Sign-in required. Esc returns to servers; r authorizes."

    defp empty_reason(%{error: error}) when is_binary(error),
      do: "Discovery failed: #{error}. Esc returns; r retries."

    defp empty_reason(%{status: :failed}), do: "Server disconnected. Esc returns; r retries."

    defp empty_reason(_server),
      do:
        "Connected; this server exposes no usable tools. Discovery notices follow when available."

    defp text_rows(text, width) do
      text
      |> String.split("\n")
      |> Enum.flat_map(&Window.wrap(&1, width))
      |> Enum.map(&{nil, Line.new([Span.new(Screen.printable(&1))])})
    end
  end
end
