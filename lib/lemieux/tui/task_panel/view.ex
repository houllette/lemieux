if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TaskPanel.View do
    @moduledoc false

    alias ExRatatui.Event.Mouse
    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Text.{Line, Span}
    alias ExRatatui.Widgets.{Block, Paragraph}
    alias Lemieux.TUI
    alias Lemieux.TUI.Activity
    alias Lemieux.TUI.Composer
    alias Lemieux.TUI.Keys
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.Takeover
    alias Lemieux.TUI.TaskForm
    alias Lemieux.TUI.TaskModels
    alias Lemieux.TUI.TaskPanel
    alias Lemieux.TUI.TaskSteer
    alias Lemieux.TUI.TaskText
    alias Lemieux.TUI.TeamSetup
    alias Lemieux.TUI.Width
    alias Lemieux.TUI.Window

    @doc "Builds the composer border badge advertising active tasks and the panel shortcut."
    @spec title(state :: TUI.t(), width :: non_neg_integer()) :: [Block.Title.t()]
    def title(state, width) when width >= 20 do
      running = Enum.count(TaskPanel.cache(state).rows, &TaskPanel.working?/1)
      count = if running > 0, do: " #{running}", else: ""
      shortcut = shortcut(state, width)

      spinner =
        if running > 0,
          do: Activity.spinner(Map.get(state.terminal.cursor_blink, :frame, 0)) <> " ",
          else: ""

      label = " #{spinner}Tasks#{count}#{shortcut} "
      style = if running > 0, do: %Style{fg: :light_yellow}, else: %Style{}

      if TaskPanel.decision(state, :open) == :allow,
        do: [
          %Block.Title{
            content: label,
            alignment: :right,
            position: :top,
            style: style
          }
        ],
        else: []
    end

    def title(_state, _width), do: []

    @doc "Returns whether `event` hits the composer Tasks badge."
    @spec badge_at?(state :: TUI.t(), event :: Mouse.t(), panes :: map() | nil) :: boolean()
    def badge_at?(state, event, panes \\ nil) do
      area = (panes || Screen.panes(state)).input

      case title(state, area.width) do
        [title] ->
          event.y == area.y and event.x >= area.x + area.width - Width.of(title.content) - 1

        [] ->
          false
      end
    end

    @doc "Returns the outer screen area occupied by the tasks panel or its nested form."
    @spec area(state :: TUI.t(), panes :: map()) :: Rect.t()
    def area(%{modal: %{form: %{kind: :steer}}}, panes), do: Takeover.tray(panes, 8)
    def area(%{modal: %{form: %{kind: :team_model}}}, panes), do: TaskModels.area(panes)
    def area(%{modal: %{form: form}}, panes) when not is_nil(form), do: Takeover.tray(panes, 12)
    def area(state, panes), do: geometry(state, panes).area

    @doc "Renders the tasks panel or its active nested form."
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), Rect.t()}]
    def render(%{modal: %{form: %{kind: :steer}}} = state, panes),
      do: TaskSteer.render(state, panes)

    def render(%{modal: %{form: %{kind: :team_model}}} = state, panes),
      do: TaskModels.render(state, panes)

    def render(%{modal: %{form: form}} = state, panes) when not is_nil(form),
      do: TaskForm.render(state, panes)

    def render(state, panes), do: render_with_geometry(state, geometry(state, panes))

    @doc "Renders the tasks panel from a precomputed geometry map."
    @spec render_with_geometry(state :: TUI.t(), g :: map()) :: [{term(), Rect.t()}]
    def render_with_geometry(state, g) do
      theme = Screen.theme(state)
      data = TaskPanel.cache(state)
      visible = TaskPanel.visible_rows(state)

      rows =
        visible
        |> Enum.slice(g.start, g.list_count)
        |> Enum.map(&task_line(&1, data.selected, state.modal.focus, theme))

      rows = if rows == [], do: [line(empty_text(state, data))], else: rows
      log_rows = g.log_rows
      maximum = max(length(log_rows) - max(g.logs.height - 1, 0), 0)
      offset = if state.modal.follow?, do: maximum, else: min(state.modal.offset, maximum)
      notice = notice(state)

      Takeover.frame(
        g.area,
        " Tasks · #{if(state.modal.view == :active, do: "Active", else: "History")} #{length(visible)} "
      ) ++
        draw(%Paragraph{text: rows, wrap: false, block: list_block(state, g, theme)}, g.list) ++
        draw(%Paragraph{text: g.detail_rows, wrap: false}, g.detail) ++
        draw(
          %Paragraph{
            text: g.preview_rows,
            wrap: false,
            block: %Block{
              title: " #{inspect_label(data.detail)} · v expand ",
              borders: [:top],
              border_style: %Style{fg: theme.text.muted}
            }
          },
          g.command
        ) ++
        draw(
          %Paragraph{
            text: log_rows,
            scroll: {offset, 0},
            wrap: false,
            block: %Block{
              title: output_title(state, data.detail),
              borders: [:top],
              border_style: focus_style(state.modal.focus == :logs, theme),
              title_style: focus_style(state.modal.focus == :logs, theme)
            }
          },
          g.logs
        ) ++
        draw(
          %Paragraph{text: notice, wrap: true, style: %Style{fg: theme.voices.activity}},
          g.notice
        ) ++
        Enum.flat_map(g.buttons, fn {_action, label, rect} ->
          draw(%Paragraph{text: label, style: %Style{fg: theme.voices.you}}, rect)
        end)
    end

    @doc "Computes layout rects, wrapped rows, and button hitboxes for the tasks panel."
    @spec geometry(state :: TUI.t(), panes :: map()) :: map()
    def geometry(state, panes) do
      data = TaskPanel.cache(state)
      theme = Screen.theme(state)
      width = max(panes.input.width - 2, 1)
      rows = TaskPanel.visible_rows(state)
      details = TaskText.details(data.detail, width, theme)
      log_lines = log_rows(data.detail, width, theme, state.modal.content)
      preview = preview_rows(data.detail, state.modal.content, width, theme)
      buttons = buttons(state)
      footer = button_height(buttons, width)
      empty? = rows == [] and is_nil(data.detail)
      list_height = min(max(length(rows), 1), 6) + if(empty?, do: 0, else: 1)
      detail_height = if empty?, do: 0, else: min(length(details), 6)
      command_height = if preview == [], do: 0, else: length(preview) + 1
      log_height = log_height(empty?, log_lines, state.modal.content)
      notice_height = notice_height(state, width, empty?)
      gap = if empty?, do: 0, else: 2

      # A confirmation must show its scope before accepting Y, even when a
      # compact tray has no room left beside its footer.
      takeover = if state.modal.confirm, do: &Takeover.area/2, else: &Takeover.tray/2

      area =
        takeover.(
          panes,
          2 + list_height + gap + detail_height + command_height + log_height + notice_height +
            footer
        )

      inner = Takeover.tray_inner(area)

      footer = min(footer, inner.height)
      notice_y = max(inner.height - footer - notice_height, 0)

      body =
        body_layout(
          notice_y,
          length(rows),
          length(details),
          command_height,
          length(log_lines),
          empty?
        )

      count = body.count
      selected = Enum.find_index(rows, &(&1.id == data.selected)) || 0
      start = max(min(selected - div(count, 2), length(rows) - count), 0)
      list = Takeover.rows(inner, 0, body.list)
      detail = Takeover.rows(inner, body.list + body.gap, body.detail)
      logs_y = detail.y + detail.height - inner.y + body.after_detail
      command = Takeover.rows(inner, logs_y, body.command)
      logs = Takeover.rows(inner, logs_y + body.command, max(notice_y - logs_y - body.command, 0))
      notice = Takeover.rows(inner, notice_y, notice_height)
      buttons = place_buttons(buttons, inner, max(inner.height - footer, 0))

      %{
        area: area,
        list: list,
        list_count: count,
        list_header: body.header,
        detail: detail,
        command: command,
        logs: logs,
        notice: notice,
        buttons: buttons,
        start: start,
        log_rows: log_lines,
        detail_rows: details,
        preview_rows: preview
      }
    end

    @doc "Allocates vertical heights between list, details, command preview, and output."
    @spec body_layout(
            height :: non_neg_integer(),
            rows :: non_neg_integer(),
            details :: non_neg_integer(),
            preview :: non_neg_integer(),
            logs :: non_neg_integer(),
            empty? :: boolean()
          ) :: map()
    def body_layout(height, _rows, _details, _preview, _logs, true) do
      %{
        count: min(height, 1),
        list: min(height, 1),
        header: 0,
        gap: 0,
        detail: 0,
        after_detail: 0,
        command: 0
      }
    end

    def body_layout(height, rows, details, preview, logs, false) do
      minimum_logs = min(height, min(logs + 1, max(min(div(height, 2), 6), 2)))
      header = min(height, 1)
      count = min(min(rows, 6), max(height - minimum_logs - 3, 0))
      list = count + header
      spare = max(height - list, 0)
      gap = if spare >= min(details, 6) + minimum_logs + 1, do: 1, else: 0
      detail = min(min(details, 6), max(spare - minimum_logs - gap, 0))
      remaining = max(spare - gap - detail, 0)
      after_detail = if remaining > minimum_logs, do: 1, else: 0
      command = if remaining - after_detail - minimum_logs >= preview, do: preview, else: 0

      %{
        count: count,
        list: list,
        header: header,
        gap: gap,
        detail: detail,
        after_detail: after_detail,
        command: command
      }
    end

    @doc "Places footer control buttons into wrapped cell rectangles inside `inner`."
    @spec place_buttons(
            buttons :: [{atom(), String.t()}],
            inner :: Rect.t(),
            top :: non_neg_integer()
          ) :: [{atom(), String.t(), Rect.t()}]
    def place_buttons(buttons, inner, top) do
      {placed, _x, _y} =
        Enum.reduce(buttons, {[], 0, top}, fn {action, label}, {placed, x, y} ->
          width = min(Width.of(label), inner.width)
          {x, y} = if x + width > inner.width, do: {0, y + 1}, else: {x, y}

          rect = %Rect{
            x: inner.x + x,
            y: inner.y + min(y, inner.height),
            width: width,
            height: if(y < inner.height, do: 1, else: 0)
          }

          {[{action, label, rect} | placed], x + width + 1, y}
        end)

      Enum.reverse(placed)
    end

    defp shortcut(_state, width) when width < 40, do: ""

    defp shortcut(state, _width) do
      cond do
        Keys.action(state.status.keys, %{code: "up", modifiers: ["shift"]}) == :tasks and
            not Composer.multiline_draft?(state) ->
          " · Shift+Up"

        Keys.action(state.status.keys, %{code: "f6", modifiers: []}) == :tasks ->
          " · F6"

        true ->
          ""
      end
    end

    defp empty_text(_state, %{error: error}) when is_binary(error), do: error

    # A refresh is background bookkeeping. Once an empty view is known, keep
    # it on screen instead of flashing a loading label every polling interval.
    defp empty_text(_state, %{loaded?: false, token: token}) when not is_nil(token),
      do: "Loading tasks…"

    defp empty_text(%{modal: %{view: :history}}, _data), do: "No completed tasks yet."

    defp empty_text(_state, _data),
      do: "No active tasks. Agents, commands and runs appear here automatically."

    defp task_line(row, selected, focus, theme) do
      selected? = row.id == selected
      active? = selected? and focus == :list

      %Line{
        style: %Style{bg: if(active?, do: theme.blocks.code_bg)},
        spans: [
          %Span{content: if(selected?, do: "› ", else: "  "), style: focus_style(active?, theme)},
          %Span{
            content:
              "#{if(row[:parent_id], do: "↳ ", else: "")}#{Map.get(row, :type_label, "Command")} · ",
            style: %Style{fg: theme.text.muted}
          },
          %Span{
            content: clean(row[:name] || row.label),
            style: %Style{
              fg: theme.children.name,
              modifiers: if(selected?, do: [:bold], else: [])
            }
          },
          %Span{
            content: " · #{Map.get(row, :status_label, row.status)}",
            style: %Style{fg: TaskText.colour(row, theme)}
          },
          %Span{
            content: if(row[:elapsed] in [nil, ""], do: " · ", else: " · #{row.elapsed} · "),
            style: %Style{fg: theme.text.muted}
          },
          %Span{
            content: Map.get(row, :description, ""),
            style: %Style{fg: theme.text.muted, modifiers: [:italic]}
          }
        ]
      }
    end

    defp list_block(_state, %{list_header: 0}, _theme), do: nil

    defp list_block(state, _geometry, theme) do
      active? = state.modal.focus == :list

      %Block{
        title: " Task list · #{if(active?, do: "focused", else: "Tab to focus")} ",
        borders: [:top],
        border_style: focus_style(active?, theme),
        title_style: focus_style(active?, theme)
      }
    end

    defp focus_style(true, theme), do: %Style{fg: theme.voices.you, modifiers: [:bold]}
    defp focus_style(false, theme), do: %Style{fg: theme.text.muted}

    defp output_title(%{modal: %{content: :instructions}} = state, %{agent_type: :team}) do
      " Assignment · scope & session · #{if(state.modal.focus == :logs, do: "focused", else: "Tab to focus")} "
    end

    defp output_title(state, detail) do
      title =
        if state.modal.content == :output,
          do: output_heading(detail, state.modal.follow?),
          else:
            "#{inspect_label(detail)} · " <>
              if(state.modal.content == :command, do: "full shell source", else: "full brief")

      " #{title} · #{if(state.modal.focus == :logs, do: "focused", else: "Tab to focus")} "
    end

    defp output_heading(nil, _follow?), do: "Output"
    defp output_heading(%{active?: false}, _follow?), do: "Result"
    defp output_heading(_detail, true), do: "Output · following"
    defp output_heading(_detail, false), do: "Output · paused"

    defp line(text), do: %Line{spans: [%Span{content: text}]}
    defp clean(text), do: String.replace(text, ~r/[\x00-\x1f\x7f]/u, " ")
    defp log_text(nil, _content), do: "Select a task to inspect its output."

    defp log_text(detail, :command),
      do: Map.get(detail, :command) || "No local command is available for this activity."

    defp log_text(detail, :instructions),
      do: detail[:instructions] || "No agent brief is available."

    defp log_text(%{logs: nil}, _content), do: "Loading output…"
    defp log_text(%{logs: "", running?: true}, _content), do: "Waiting for output…"
    defp log_text(%{logs: ""}, _content), do: "No output."
    defp log_text(detail, _content), do: detail.logs || ""

    defp log_rows(detail, width, theme, content) do
      TaskText.lines(
        log_text(detail, content),
        content,
        detail && detail[:kind],
        max(width, 1),
        theme
      )
    end

    defp notice(%{modal: %{confirm: %{prompt: prompt}}}), do: "#{prompt}  Y confirm · Esc back"

    defp notice(%{modal: %{operation: operation, operation_notice: "Stop requested" <> _}})
         when not is_nil(operation),
         do: "Stopping task…"

    defp notice(%{modal: %{operation: operation}}) when not is_nil(operation),
      do: "Updating task…"

    defp notice(%{modal: %{notice: notice}}) when is_binary(notice), do: notice

    defp notice(state) do
      unavailable =
        case TaskPanel.selected(state) do
          %{kind: :external} -> "Stop unavailable: observation only · "
          %{agent_type: :team, active?: true} -> ""
          %{running?: false} -> "Stop unavailable: task finished · "
          _row -> ""
        end

      unavailable <>
        if(state.modal.focus == :logs,
          do: "Output focused · ↑↓ scroll · Home/End · Tab task list · Shift+↓ / Esc close",
          else:
            "Task list focused · ↑↓ select · v toggle details · Tab output · Shift+↓ / Esc close"
        )
    end

    defp notice_height(%{modal: %{notice: nil}}, _width, true), do: 0
    defp notice_height(%{modal: %{confirm: nil}}, _width, _empty?), do: 1
    defp notice_height(state, width, false), do: length(Window.wrap(notice(state), width))

    defp preview_rows(detail, :output, width, theme) do
      if inspectable?(detail) do
        content = if detail[:kind] == :agent, do: :instructions, else: :command
        detail |> log_rows(width, theme, content) |> Enum.take(2)
      else
        []
      end
    end

    defp preview_rows(_detail, _content, _width, _theme), do: []
    defp log_height(true, _lines, _content), do: 0
    defp log_height(false, lines, :output), do: min(length(lines), 6) + 1
    defp log_height(false, lines, _content), do: min(length(lines), 14) + 1

    defp inspectable?(%{kind: :agent}), do: true
    defp inspectable?(%{command: command}), do: is_binary(command)
    defp inspectable?(_row), do: false
    defp inspect_label(%{kind: :agent}), do: "Instructions"
    defp inspect_label(_row), do: "Command"

    defp button_height(buttons, width) do
      {_x, rows} =
        Enum.reduce(buttons, {0, 1}, fn {_action, label}, {x, rows} ->
          length = min(Width.of(label), width)
          if x + length > width, do: {length + 1, rows + 1}, else: {x + length + 1, rows}
        end)

      rows
    end

    defp draw(_widget, %{width: width, height: height}) when width <= 0 or height <= 0, do: []
    defp draw(widget, rect), do: [{widget, rect}]

    defp buttons(%{modal: %{confirm: confirm}}) when not is_nil(confirm),
      do: [{:confirm, "[y Confirm]"}, {:back, "[Esc Back]"}]

    defp buttons(state) do
      data = TaskPanel.cache(state)
      selected = TaskPanel.selected(state)
      active = Enum.count(data.rows, &TaskPanel.active?/1)
      history = length(data.rows) - active

      (stop_button(selected) ++
         [{:active, "[1 Active #{active}]"}, {:history, "[2 History #{history}]"}] ++
         inspector_button(selected, state.modal.content) ++
         row_controls(selected, data.monitoring?) ++ TaskModels.buttons(state))
      |> maybe(TeamSetup.available?(state, "orchestrated"), {:start_team, "[g Start team]"})
      |> maybe(TeamSetup.available?(state, "swarm"), {:start_swarm, "[u Start swarm]"})
      |> maybe(data.sources != [], {:add, "[a Add watch]"})
      |> Kernel.++([{:close, "[Esc Close]"}])
    end

    # First in the footer so narrow/short trays cannot clip the human stop
    # control behind navigation and observation controls.
    defp stop_button(%{agent_type: :team, active?: true}), do: [{:cancel, "[c Stop member]"}]

    defp stop_button(%{running?: true, kind: kind})
         when kind in [:command, :agent, :verification],
         do: [{:cancel, "[c Stop task]"}]

    defp stop_button(_row), do: []

    defp inspector_button(%{command: command}, :output) when is_binary(command),
      do: [{:inspect, "[v Expand command]"}]

    defp inspector_button(%{command: command}, _content) when is_binary(command),
      do: [{:inspect, "[v Show output]"}]

    defp inspector_button(%{kind: :agent}, :output), do: [{:inspect, "[v Instructions]"}]
    defp inspector_button(%{kind: :agent}, _content), do: [{:inspect, "[v Show output]"}]
    defp inspector_button(_row, _content), do: []

    defp row_controls(nil, _monitoring?), do: []

    defp row_controls(%{agent_type: :team, steerable?: true}, _), do: [{:steer, "[t Message]"}]

    defp row_controls(%{kind: :agent} = row, _monitoring?),
      do: maybe([], row[:steerable?], {:steer, "[t Steer agent]"})

    defp row_controls(%{managed?: true}, _monitoring?), do: []

    defp row_controls(row, monitoring?) do
      []
      |> maybe(row.watching?, {:stop, "[s Pause tracking]"})
      |> maybe(resumable?(row, monitoring?), {:watch, "[w Resume tracking]"})
      |> maybe(
        row.watching? and not row.delivered?,
        {:follow_up, "[f Auto-resume: #{if(row.follow_up?, do: "on", else: "off")}]"}
      )
      |> maybe(
        not row.running? and (row.delivered? or row.watch_id == nil),
        {:clear, "[x Clear logs]"}
      )
      |> maybe(is_binary(row.url) and row.url != "", {:link, "[o Open run]"})
    end

    defp resumable?(row, monitoring?) do
      not row.watching? and monitoring? and
        (row.running? or (row.source != "background" and row.observation == "stopped"))
    end

    @doc "Returns the maximum log scroll offset for the current panel geometry."
    @spec max_scroll(state :: TUI.t()) :: non_neg_integer()
    def max_scroll(state) do
      g = geometry(state, Screen.panes(state))
      max(length(g.log_rows) - max(g.logs.height - 1, 0), 0)
    end

    @doc "Returns the panel target hit by a left-click event."
    @spec mouse_target(state :: TUI.t(), event :: Mouse.t()) ::
            {:button, atom()} | {:list, non_neg_integer()} | :logs | :outside | :inside
    def mouse_target(state, event) do
      g = geometry(state, Screen.panes(state))
      hit = Enum.find(g.buttons, fn {_action, _label, rect} -> Takeover.inside?(event, rect) end)

      cond do
        hit != nil ->
          {action, _label, _rect} = hit
          {:button, action}

        Takeover.inside?(event, g.list) ->
          {:list, g.start + max(event.y - g.list.y - g.list_header, 0)}

        Takeover.inside?(event, g.logs) ->
          :logs

        not Takeover.inside?(event, g.area) ->
          :outside

        true ->
          :inside
      end
    end

    @doc "Returns a user-facing refusal notice when an action is unsupported on `row`, or `nil`."
    @spec unsupported_notice(action :: atom(), row :: map()) :: String.t() | nil
    def unsupported_notice(:steer, %{kind: :agent, steerable?: true}), do: nil
    def unsupported_notice(:steer, _row), do: "This task does not accept steering."

    def unsupported_notice(action, %{kind: :agent})
        when action in [:stop, :watch, :follow_up, :clear],
        do: "Agent assignments expose instructions, output, steering and cancellation."

    def unsupported_notice(action, %{kind: :verification})
        when action in [:watch, :stop, :follow_up, :clear],
        do:
          "Verification belongs to this turn. Stop task cancels the check; tracking cannot be paused."

    def unsupported_notice(action, %{managed?: true})
        when action in [:watch, :stop, :follow_up, :clear],
        do: "This agent manages completion. You can inspect or cancel its command."

    def unsupported_notice(:cancel, %{kind: :external}),
      do: "Stop unavailable: this source only supports observation."

    def unsupported_notice(:cancel, %{agent_type: :team, active?: true}), do: nil

    def unsupported_notice(:cancel, %{running?: false}),
      do: "Stop unavailable: this task has already finished."

    def unsupported_notice(:follow_up, row) when not row.watching? or row.delivered?,
      do: "Auto-resume can be changed while tracking is active."

    def unsupported_notice(:watch, %{source: "background", running?: false}),
      do: "This activity has finished. Its result is in History."

    def unsupported_notice(_action, _row), do: nil

    @doc "Builds the confirmation prompt for stopping a task."
    @spec cancel_prompt(row :: map()) :: String.t()
    def cancel_prompt(%{agent_type: :writer} = row),
      do: "Stop task #{row.name}? This cancels all writers in this batch."

    def cancel_prompt(%{agent_type: :team} = row),
      do: "Stop member #{row.name} and cancel its assignments? Other members can continue."

    def cancel_prompt(%{kind: :verification}),
      do: "Stop task Post-answer verification? The answer is kept and no repair request starts."

    def cancel_prompt(row),
      do: "Stop task #{Map.get(row, :name, row.id)}? Its retained output is kept."

    @doc "Formats a task error reason for display."
    @spec describe(reason :: term()) :: String.t()
    def describe(:invalid_github_target),
      do: "GitHub needs owner/repo, a numeric run ID and the full 40-character commit SHA."

    def describe(:already_delivered),
      do: "This result was already delivered; it will not trigger another model turn."

    def describe(:invalid_deadline), do: "Choose a deadline from 1 to 43200 minutes."

    def describe(:external_job_cannot_be_cancelled),
      do: "External jobs expose observation controls only."

    def describe(:session_disconnected), do: "This session is disconnected."
    def describe(:session_unavailable), do: "This session is disconnected."
    def describe({:model, :busy}), do: "Wait for this turn to finish before changing models."

    def describe({:model, :model_unavailable}),
      do: "This model is no longer available. Choose another."

    def describe({:model, :teams_disabled}), do: "Teams are disabled in this session."
    def describe({:model, :session_unavailable}), do: "This session is disconnected."
    def describe({:model, :stale_model}), do: "The model has changed. Reopen the picker."
    def describe(:invalid_message), do: "Team messages must be 1–4096 UTF-8 bytes."

    def describe(reason) when reason in [:unknown_member, :stale_member],
      do: "This member is no longer available."

    def describe(:already_finished), do: "This task has already finished; its output is kept."
    def describe(:not_running), do: "This task is no longer running; its output is kept."
    def describe(:native_tasks_unavailable), do: "This host does not expose native tasks."
    def describe(reason), do: "Could not update task: #{inspect(reason)}"

    defp maybe(list, true, item), do: list ++ [item]
    defp maybe(list, _false, _item), do: list
  end
end
