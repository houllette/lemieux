if Code.ensure_loaded?(ExRatatui.Layout.Rect) do
  defmodule Lemieux.TUI.MCPPanel do
    @moduledoc "Draws the compact MCP server list and selected server details."

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Text.Line
    alias ExRatatui.Text.Span
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.TUI.Takeover
    alias Lemieux.TUI.Theme
    alias Lemieux.TUI.Window
    alias Lemieux.TUI.Wizard.View
    alias Lemieux.TUI.WizardStyle

    @doc "Draws the server panel above the transcript and input."
    @spec render(flow :: map(), panes :: map(), accent :: term(), theme :: Theme.t()) :: [
            {term(), Rect.t()}
          ]
    def render(flow, panes, accent, theme \\ Theme.default())

    def render(%{mode: mode} = flow, panes, accent, theme) when mode in [:tools, :tool] do
      look = WizardStyle.new(theme, accent)
      area = Takeover.area(panes, 24)

      body = %Rect{
        x: area.x + 2,
        y: area.y + 2,
        width: max(area.width - 4, 1),
        height: max(area.height - 4, 1)
      }

      rows = inspection_rows(flow, body.width, accent)
      offset = inspection_offset(flow, length(rows), body.height)
      footer = %Rect{x: body.x, y: area.y + area.height - 2, width: body.width, height: 1}

      Takeover.frame(area, WizardStyle.block(" MCP · #{flow.inspection_name} ", look)) ++
        [
          {%Paragraph{text: Enum.slice(rows, offset, body.height)}, body},
          {%Paragraph{
             style: look.hint,
             text:
               if(mode == :tool,
                 do: "↑↓ / PgUp/PgDn scroll · Esc tools",
                 else: "↑↓ tools · Enter inspect · Esc servers"
               )
           }, footer}
        ]
    end

    def render(flow, panes, accent, theme) do
      look = WizardStyle.new(theme, accent)
      height = min(max(length(flow.statuses) + 11, 15), 18)
      area = Takeover.area(panes, height)

      body = %Rect{
        x: area.x + 2,
        y: area.y + 2,
        width: max(area.width - 4, 1),
        height: max(area.height - 5, 1)
      }

      footer = %Rect{x: area.x + 2, y: area.y + area.height - 2, width: body.width, height: 1}

      {body, notice} = server_notice(flow, body, footer, look)

      Takeover.frame(area, WizardStyle.block(" MCP servers ", look)) ++
        notice ++
        [
          {%Paragraph{text: body(flow, look, body.height), wrap: true}, body},
          {%Paragraph{
             style: look.hint,
             text:
               "↑↓ · Enter tools · r reconnect · o on/off · a add · d remove · Shift+D delete · Esc close"
           }, footer}
        ]
    end

    # A result can include both a path and export instructions. Reserve
    # wrapped lines before laying out the list so its last rows cannot hide them.
    defp server_notice(%{notice: nil}, body, _, _), do: {body, []}

    defp server_notice(flow, body, footer, look) do
      style = if flow.confirm_delete || flow.confirm_remove, do: look.warning, else: look.activity
      lines = text_rows(flow.notice, body.width)
      height = min(length(lines), max(body.height - 2, 1))
      rect = %{footer | y: max(footer.y - height, 0), height: height}
      body = %{body | height: max(rect.y - body.y, 0)}
      {body, [{%Paragraph{text: flow.notice, wrap: true, style: style}, rect}]}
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

    @doc false
    @spec scroll(flow :: map(), panes :: map(), by :: integer()) :: map()
    def scroll(flow, panes, by) do
      area = Takeover.area(panes, 24)
      count = length(inspection_rows(flow, max(area.width - 4, 1), :white))
      offset = min(max(flow.detail_scroll + by, 0), max(count - max(area.height - 4, 1), 0))
      %{flow | detail_scroll: offset}
    end

    defp inspection_offset(%{mode: :tool} = flow, count, height),
      do: min(flow.detail_scroll, max(count - height, 0))

    defp inspection_offset(flow, _count, height), do: max(flow.tool_selected - height + 3, 0)

    defp inspection_rows(%{inspection: nil}, _width, _accent),
      do: [Line.new([Span.new("Loading cached tool catalog…")])]

    defp inspection_rows(%{mode: :tool} = flow, width, _accent) do
      case Enum.at(flow.inspection.tools, flow.tool_selected) do
        nil -> text_rows("Tool no longer available; Esc returns to tools.", width)
        tool -> text_rows(tool.detail_text, width)
      end
    end

    defp inspection_rows(flow, width, accent) do
      inspection = flow.inspection
      header = text_rows("#{flow.inspection_name}: #{inspection.server.status}", width)

      tools =
        inspection.tools
        |> Enum.with_index()
        |> Enum.map(fn {tool, index} ->
          selected? = flow.tool_selected == index
          style = if selected?, do: %Style{fg: accent, modifiers: [:bold]}, else: %Style{}

          Line.new([
            Span.new(
              "#{if selected?, do: "›", else: " "} #{tool.name} · #{tool.reason || "enabled"}",
              style: style
            )
          ])
        end)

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
      |> Enum.map(&Line.new([Span.new(&1)]))
    end

    defp body(%{statuses: []}, _look, _height),
      do: "No MCP servers configured.\n\nPress a to add a server."

    defp body(flow, look, height) do
      heading = [Line.new([Span.new("Configured servers", style: look.prompt)]), Line.new([])]

      servers =
        flow.statuses
        |> View.visible(flow.selected, max(height - 6, 1))
        |> Enum.map(fn {status, index} ->
          {marker, style} = WizardStyle.selection(flow.selected == index, look)
          state = condition(status)

          Line.new([
            Span.new("#{marker}#{status.name}", style: style),
            Span.new("  ·  #{status.transport}  ·  #{status.tool_count} tools#{state}")
          ])
        end)

      heading ++ servers ++ status_lines(flow)
    end

    # What the session last said about the server: a connection still
    # running, one waiting for somebody to sign in, one that failed, or off.
    defp condition(%{status: :connecting}), do: " · connecting…"
    defp condition(%{status: :needs_auth}), do: " · needs sign-in (r)"
    defp condition(%{status: :failed}), do: " · failed"
    defp condition(%{enabled?: false}), do: " · off"
    defp condition(_status), do: ""

    defp status_lines(flow) do
      selected = Enum.at(flow.statuses, flow.selected)

      case selected do
        nil ->
          []

        %{enabled?: false} ->
          [Line.new([]), Line.new([Span.new("Off for this session")])]

        %{status: :needs_auth} ->
          [
            Line.new([]),
            Line.new([
              Span.new("Waiting for you to sign in. Press r to open the authorization page.")
            ])
          ]

        %{error: error} when is_binary(error) ->
          [Line.new([]), Line.new([Span.new("Connection error: #{error}")])]

        _server ->
          []
      end
    end
  end
end
