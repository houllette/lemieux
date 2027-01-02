# The screen projects callback state into widgets without owning the editor or session.
# Keep it behind the same optional dependency guard as Lemieux.TUI.
if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Screen do
    @moduledoc "Projects a TUI state into a complete terminal frame and shared viewport geometry."

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Text.Line
    alias ExRatatui.Text.Span
    alias ExRatatui.Widgets.Block
    alias ExRatatui.Widgets.Clear
    alias ExRatatui.Widgets.Paragraph
    alias ExRatatui.Widgets.Textarea
    alias Lemieux.Conversation
    alias Lemieux.ID.Shorthand
    alias Lemieux.ModelSpec
    alias Lemieux.TUI
    alias Lemieux.TUI.AccessProgram
    alias Lemieux.TUI.Activity
    alias Lemieux.TUI.Art
    alias Lemieux.TUI.Boot
    alias Lemieux.TUI.Chrome
    alias Lemieux.TUI.Colour
    alias Lemieux.TUI.Followup
    alias Lemieux.TUI.Layout
    alias Lemieux.TUI.MCPPanel
    alias Lemieux.TUI.MCPStatus
    alias Lemieux.TUI.Modal
    alias Lemieux.TUI.PlanPanel
    alias Lemieux.TUI.Policy
    alias Lemieux.TUI.QuestionPanel
    alias Lemieux.TUI.Renderer
    alias Lemieux.TUI.Responsive
    alias Lemieux.TUI.RichText
    alias Lemieux.TUI.Selection
    alias Lemieux.TUI.Status
    alias Lemieux.TUI.Suggestions
    alias Lemieux.TUI.Takeover
    alias Lemieux.TUI.TaskPanel
    alias Lemieux.TUI.Theme
    alias Lemieux.TUI.Turn
    alias Lemieux.TUI.Width
    alias Lemieux.TUI.Window
    alias Lemieux.TUI.Wizard.Input

    @doc false
    @spec render(TUI.t(), map(), (map() -> list())) :: list()
    def render(%TUI{terminal: %{repaint: repaint}}, frame, _completion_widgets)
        when is_integer(repaint) and repaint > 0,
        do: repaint_frame(frame)

    def render(state, frame, completion_widgets),
      do: state |> widgets(frame, completion_widgets) |> for_terminal(state)

    defp widgets(%TUI{overlay: %{} = overlay} = state, frame, _completion_widgets),
      do: overlay(state, overlay, drawable(frame))

    defp widgets(state, frame, completion_widgets) do
      frame = drawable(frame)
      {panes, problem} = arranged(state, frame)
      {transcript_area, task_geometry} = task_transcript_area(state, panes)

      base =
        transcript_widgets(state, transcript_area, problem) ++
          status(state, panes.status) ++
          input_widgets(state, panes.input) ++
          queued_widgets(state, panes) ++
          plan_widgets(state, panes)

      cond do
        not is_nil(task_geometry) ->
          base ++ TaskPanel.View.render_with_geometry(state, task_geometry)

        not is_nil(state.modal) ->
          base ++ Modal.render(state, panes)

        true ->
          case {state.tools.question_flow, state.tools.mcp_flow} do
            {nil, nil} ->
              base ++ completion_widgets.(panes)

            {nil, %{mode: :add, questionnaire: form} = manager} ->
              form =
                Map.merge(form, %{notice: manager.notice || form.notice, busy?: manager.busy?})

              base ++ question_panel(form, panes, state)

            {nil, flow} ->
              flow = Map.put(flow, :submit_label, Input.submit_label(state))
              base ++ MCPPanel.render(flow, panes, accent(state), theme(state))

            {flow, _mcp_flow} ->
              base ++ question_panel(flow, panes, state)
          end
      end
    end

    defp task_transcript_area(%{overlay: nil, modal: %{kind: :tasks, form: nil}} = state, panes) do
      geometry = TaskPanel.View.geometry(state, panes)
      {clip_transcript(panes.transcript, geometry.area), geometry}
    end

    defp task_transcript_area(%{modal: %{kind: :tasks}} = state, panes) do
      area = TaskPanel.area(state, panes)
      {clip_transcript(panes.transcript, area), nil}
    end

    defp task_transcript_area(_state, panes), do: {panes.transcript, nil}

    defp clip_transcript(transcript, area) do
      %{transcript | height: max(min(transcript.height, area.y - transcript.y), 0)}
    end

    # Painting over a transcript header leaves the provisional model name
    # visible through shorter boot-log rows as soon as the person types.
    defp transcript_widgets(%TUI{resume: %{startup_status: :loading}} = state, area, _problem),
      do: Boot.render(state, area)

    defp transcript_widgets(state, area, problem),
      do: [{transcript(state, area, problem), area}]

    # The theme as well as the accent: what a person answered is drawn from
    # the theme's slots, which a pale page re-picks (`Lemieux.TUI.QuestionPanel`).
    defp question_panel(flow, panes, state),
      do:
        QuestionPanel.render(
          Map.put(flow, :submit_key, Input.submit_label(state)),
          panes,
          state.input,
          accent(state),
          theme(state),
          cursor_style(state)
        )

    # What this terminal can show, applied to the finished frame so it reaches
    # every colour on it — the theme's, the syntax highlighter's, `/color`'s,
    # and whatever a host's status line or renderer chose — rather than each
    # place that picks one. Two adaptations, each skipped where it is not
    # needed, so the common terminal pays for neither:
    #
    #   * On a terminal without 24-bit colour every RGB colour becomes its
    #     nearest palette colour (`Lemieux.TUI.Colour`): macOS Terminal before
    #     macOS 26 and GNU screen 4 drew `38;2;…` as dim text on yellow.
    #   * Under a palette drawn for a pale page (`Lemieux.TUI.Theme.pale?/1`),
    #     dim text is drawn in the palette's muted colour instead. Terminals
    #     dim by fading towards the background, which on white leaves a faint
    #     black at 3.9:1 and a faint grey near 2:1 — tool output and the
    #     status row unreadable under the very palette meant to fix that.
    defp for_terminal(widgets, state) do
      theme = theme(state)
      depth = Map.get(state.terminal, :colours, :truecolor)

      faint =
        if Theme.pale?(theme), do: %{muted: theme.text.muted, plain: theme.text.plain}

      if depth == :truecolor and is_nil(faint),
        do: widgets,
        else: adapt(widgets, %{depth: depth, faint: faint})
    end

    defp adapt(%Style{} = style, how) do
      style = undimmed(style, how.faint)

      %{
        style
        | fg: adapt(style.fg, how),
          bg: adapt(style.bg, how),
          underline_color: adapt(style.underline_color, how)
      }
    end

    defp adapt(%Line{spans: spans, style: style} = line, how),
      do:
        line
        |> Map.delete(:copy)
        |> Map.merge(%{spans: adapt(spans, how), style: adapt(style, how)})

    defp adapt({:rgb, _red, _green, _blue} = colour, %{depth: depth}),
      do: Colour.for_depth(colour, depth)

    defp adapt(list, how) when is_list(list), do: Enum.map(list, &adapt(&1, how))

    defp adapt(tuple, how) when is_tuple(tuple),
      do: tuple |> Tuple.to_list() |> adapt(how) |> List.to_tuple()

    defp adapt(map, how) when is_map(map),
      do: :maps.map(fn _key, value -> adapt(value, how) end, map)

    defp adapt(other, _how), do: other

    defp undimmed(style, nil), do: style

    defp undimmed(%Style{modifiers: modifiers} = style, %{muted: muted, plain: plain}) do
      if :dim in modifiers do
        fg = if style.fg in [nil, plain], do: muted, else: style.fg
        %{style | fg: fg, modifiers: List.delete(modifiers, :dim)}
      else
        style
      end
    end

    # After the terminal was handed to an editor and back, what is on the glass
    # is not what the renderer believes it last drew, and it repaints only
    # the cells it thinks changed. One frame of hidden blanks makes every cell
    # differ from the one before it and from the one after, so this frame and
    # the next are both drawn in full. See `Lemieux.TUI.ExternalEditor`.
    @doc false
    @spec repaint(TUI.t()) :: TUI.t()
    def repaint(state) do
      send(self(), :repaint_done)
      put_in(state.terminal.repaint, 1)
    end

    defp repaint_frame(frame) do
      width = max(frame.width, 1)
      height = max(frame.height, 1)
      blank = String.duplicate(" ", width)

      [
        {%Paragraph{
           text: Enum.map(1..height, fn _row -> Line.new([Span.new(blank)]) end),
           style: %Style{modifiers: [:hidden]}
         }, %Rect{x: 0, y: 0, width: width, height: height}}
      ]
    end

    defp overlay(state, overlay, frame_size) do
      area = %Rect{x: 0, y: 0, width: frame_size.width, height: frame_size.height}

      if state.resume.startup_status != :loading and overlay.frame >= overlay.frames - 1 do
        [{%Clear{}, area}]
      else
        banner = [{_widget, rect}] = startup_banner(state, overlay, area)
        banner_bottom = rect.y + rect.height + 1

        boot =
          if Map.get(overlay, :boot?, true) and state.resume.startup_status in [:loading, :ready] and
               state.terminal.boot.steps != [],
             do:
               Boot.render(state, %Rect{
                 x: 0,
                 y: min(banner_bottom, area.height),
                 width: area.width,
                 height: max(area.height - banner_bottom - 1, 0)
               }),
             else: []

        [{%Clear{}, area}] ++ banner ++ boot
      end
    end

    defp startup_banner(state, %{art: art} = overlay, area)
         when not is_nil(art) and area.width >= art.cols and area.height >= 14 do
      widget = Art.paragraph(art, theme(state).name == "mono")

      background =
        if overlay.background && theme(state).name != "mono", do: hex_colour(overlay.background)

      widget = %{widget | style: %Style{bg: background}}

      [
        {widget,
         %Rect{
           x: max(div(area.width - art.cols, 2), 0),
           y: 0,
           width: min(art.cols, area.width),
           height: min(art.rows, 10)
         }}
      ]
    end

    defp startup_banner(state, overlay, area) do
      widget = %Paragraph{
        text: overlay.text,
        alignment: :center,
        style: %Style{fg: theme(state).voices.activity, modifiers: [:bold]}
      }

      [{widget, %Rect{x: 0, y: 0, width: area.width, height: min(area.height, 1)}}]
    end

    defp hex_colour("#" <> hex) do
      <<r, g, b>> = Base.decode16!(hex, case: :mixed)
      {:rgb, r, g, b}
    end

    # What the accents are drawn in: the transcript rails, the input cursor
    # and the highlighted completion. An explicit `/color` wins over Elixir
    # mode's own colour — it is the one thing on this screen that was asked
    # for by name, and the mode is named in the footer either way.
    @doc false
    @spec accent(TUI.t()) :: Style.color() | nil
    def accent(%TUI{appearance: %{colour: colour}}) when not is_nil(colour), do: colour
    def accent(%TUI{elixir_mode?: true} = state), do: theme(state).elixir_accent
    def accent(state), do: theme(state).accent

    @doc false
    @spec theme(TUI.t()) :: Theme.t()
    def theme(%TUI{appearance: %{theme: %Theme{} = theme}}), do: theme
    def theme(_state), do: Theme.default()

    # What `/theme` picks from: the registry `new/1` built, or the shipped
    # three for a state built without one.
    @doc false
    @spec themes(TUI.t()) :: Theme.registry()
    def themes(%TUI{appearance: %{themes: %{} = themes}}), do: themes
    def themes(_state), do: Theme.shipped()

    # How each tool's receipt is drawn: the registry `new/1` built, or the
    # built-ins for a state built without one.
    @doc false
    @spec renderers(TUI.t()) :: map()
    def renderers(%TUI{status: %{renderers: %{} = renderers}}), do: renderers
    def renderers(_state), do: Renderer.builtin()
    # The panes, from the size the last resize reported. Shared by the draw
    # and by everything that happens between draws — paging, mouse
    # hit-testing, drag selection, counting the rows a line adds — because a
    # page that disagreed with the pane would scroll past what it had just
    # shown, and a click that disagreed would select the wrong row. Computed
    # rather than remembered: a host's status line may change its height
    # between frames, and `render/2` cannot write what it laid out.
    @doc false
    @spec panes(TUI.t()) :: map()
    def panes(state) do
      {panes, _problem} =
        arranged(state, %{width: state.terminal.width, height: state.terminal.height})

      panes
    end

    # A terminal that reports no size (an unsized pty, some containers and
    # editors) hands over a 0×0 frame. Every measurement below assumes at
    # least one cell, and such a frame used to fail every render with a
    # clause error in `Layout.input_height/2`. It is drawn as the smallest
    # frame instead.
    defp drawable(%{width: width, height: height} = frame),
      do: %{frame | width: max(width, 1), height: max(height, 1)}

    # Ask the host for status height once so all panes use the same measurement.
    defp arranged(state, frame) do
      needs = %{
        input: Layout.input_height(ExRatatui.textarea_get_value(state.input), frame.width),
        status: Status.height(status_line(state), frame.height)
      }

      case Layout.arrange(Layout.module(state.status.layout), frame, needs) do
        {:ok, panes} ->
          {reserved(panes, state), nil}

        {:fallback, panes, reason} ->
          {reserved(panes, state), reason}
      end
    end

    # The plan sits above the queued inputs. Each reserves its rows from
    # the transcript before the question panel is positioned.
    defp reserved(panes, state) do
      panes = reserve_panel(panes, queued_area(state, panes))
      panes = reserve_panel(panes, plan_area(state, panes))
      reserve_question_panel(state, panes)
    end

    defp reserve_panel(panes, nil), do: panes

    defp reserve_panel(panes, area),
      do: %{panes | transcript: clip_transcript(panes.transcript, area)}

    @doc false
    @spec plan_area(state :: TUI.t(), panes :: map()) :: Rect.t() | nil
    def plan_area(%{tools: %{question_flow: flow}}, _panes) when not is_nil(flow), do: nil
    def plan_area(%{modal: modal}, _panes) when not is_nil(modal), do: nil

    def plan_area(state, panes) do
      bottom =
        case queued_area(state, panes) do
          nil -> panes.input.y
          area -> area.y
        end

      rows = PlanPanel.rows(state, bottom - panes.transcript.y)

      if rows > 0 and bottom - rows - panes.transcript.y >= 3,
        do: %Rect{x: panes.input.x, y: bottom - rows, width: panes.input.width, height: rows}
    end

    defp plan_widgets(state, panes) do
      case plan_area(state, panes) do
        nil -> []
        area -> PlanPanel.render(state, area)
      end
    end

    defp queued_area(%{tools: %{question_flow: flow}}, _panes) when not is_nil(flow), do: nil
    defp queued_area(%{history: %{queued: []}}, _panes), do: nil

    defp queued_area(state, panes) do
      transcript = panes.transcript
      available = panes.input.y - transcript.y - 3
      rows = min(length(state.history.queued) + 2, available)

      if rows >= 3 do
        area = %Rect{
          x: panes.input.x,
          y: panes.input.y - rows,
          width: panes.input.width,
          height: rows
        }

        status = panes.status

        if area.x < status.x + status.width and status.x < area.x + area.width and
             area.y < status.y + status.height and status.y < area.y + area.height,
           do: nil,
           else: area
      end
    end

    defp queued_widgets(state, panes) do
      case queued_area(state, panes) do
        nil -> []
        area -> [{queued_panel(state, area), area}]
      end
    end

    defp queued_panel(state, area) do
      room = area.height - 2
      selected = state.history.queued_selected
      start = max(min(selected - room, length(state.history.queued) - room), 0)
      shown = state.history.queued |> Enum.with_index(1) |> Enum.slice(start, room)

      lines =
        Enum.map(shown, fn {message, number} ->
          marker = if number == selected, do: "› ", else: "  "
          preview = queued_preview(message, max(area.width - 8, 1))
          style = %Style{fg: theme(state).voices.you_text}
          Line.new([Span.new("#{marker}#{number}. #{preview}", style: style)])
        end)

      %Paragraph{
        text: lines,
        wrap: false,
        block: %Block{
          title: " queued inputs (#{length(state.history.queued)}/9) ",
          borders: [:all],
          border_type: :rounded,
          border_style: %Style{fg: theme(state).text.muted},
          padding: {1, 1, 0, 0}
        }
      }
    end

    defp queued_preview(message, width) do
      clean = message |> String.replace(~r/\s+/, " ") |> String.trim()

      if String.length(clean) > width,
        do: String.slice(clean, 0, max(width - 1, 1)) <> "…",
        else: clean
    end

    defp reserve_question_panel(%{tools: %{question_flow: nil}}, panes), do: panes

    defp reserve_question_panel(%{tools: %{question_flow: flow}}, panes) do
      panel = QuestionPanel.area(flow, panes)
      transcript = panes.transcript

      if transcript.y < panel.y and transcript.y + transcript.height > panel.y do
        %{panes | transcript: %{transcript | height: panel.y - transcript.y}}
      else
        panes
      end
    end

    @doc false
    @spec transcript_pane(TUI.t()) :: map()
    def transcript_pane(state), do: panes(state).transcript

    # The width transcript rows wrap to: the transcript pane's, less its padding.
    @doc false
    @spec columns(TUI.t()) :: pos_integer()
    def columns(state), do: inner(transcript_pane(state).width)

    # `nil` is the shipped layout, which is what `Lemieux.TUI.Status.module/1`
    # is for — one field holding "whatever was configured" rather than two,
    # one of them saying whether anything was.
    defp status_line(state), do: Status.module(state.status.line)

    # Reverse video rather than a colour: the transcript already spends its
    # palette on meaning — errors red, questions cyan — and a selection that
    # painted over those would hide exactly what somebody is selecting closely
    # enough to copy. Reversing keeps them and is unmistakable.
    @selection_style %Style{modifiers: [:reversed]}

    defp transcript(state, %Rect{} = pane, problem) do
      width = inner(pane.width)
      {height, gap?, live} = live_layout(state, pane)

      view =
        Window.view(
          state.lines,
          width,
          height,
          state.scroll,
          row_renderer(state, width)
        )

      %Paragraph{
        text: selected(state, view) ++ activity_gap(gap?, view.rows) ++ live,
        # Already wrapped, to the same width the window measured against. Left
        # to the widget, the wrap would happen after the count of what fits,
        # and the pane would show fewer rows than it was asked for without
        # ever saying so.
        wrap: false,
        block: %Block{
          title: header(state, pane.width - 2),
          # A pane that is not showing the newest line has to say so, or it
          # looks like an agent that stopped talking. A layout that could not
          # be drawn says so here too, on every frame until it is fixed.
          titles: scrollback(view.offset, theme(state)) ++ layout_notice(problem),
          # Terminal selection copies cells exactly as drawn. Horizontal rails
          # keep the pane identity and mode colour without putting a `│` at
          # both ends of every copied transcript row; padding preserves the
          # same content width as the old lateral borders.
          borders: if(view.offset > 0, do: [:top, :bottom], else: [:top]),
          border_type: :rounded,
          border_style: %Style{fg: accent(state)},
          padding: {1, 1, 0, 0}
        }
      }
    end

    defp header(state, width) do
      {identity, metadata} = header_parts(state)
      badge = header_badges(state, width)

      text =
        Responsive.header(
          identity,
          metadata,
          max(width - Width.of(badge), 0),
          Chrome.frame(state),
          if(badge == "", do: " ", else: "")
        )

      if badge == "" do
        text
      else
        Line.new([
          Span.new(text),
          Span.new(badge, style: %Style{fg: theme(state).children.fail, modifiers: [:bold]})
        ])
      end
    end

    # Reserve the qualifier before the ticker's viewport is measured: otherwise
    # the service setting disappears while the metadata scrolls past it.
    defp header_badges(state, width) do
      access = state.session_view
      tier = priority_label(state.conversation.priority || state.conversation.fast_mode)

      case join_badges(access_badges(access, &String.upcase/1) ++ [tier]) do
        "" ->
          ""

        label ->
          text = " · #{label} "

          if Width.of(text) <= width do
            text
          else
            compact = access |> access_badges(&AccessProgram.compact_label/1) |> join_badges()
            fit_badges(compact, tier, width)
          end
      end
    end

    defp fit_badges(access, nil, width), do: Responsive.fit(access, width)
    defp fit_badges("", tier, width), do: Responsive.fit(tier, width)

    defp fit_badges(access, tier, width) do
      case width - Width.of(" · " <> tier) do
        remaining when remaining > 0 -> Responsive.fit(access, remaining) <> " · " <> tier
        _narrow -> Responsive.fit(tier, width)
      end
    end

    defp access_badges(view, label) do
      requested = view.requested_access_program
      confirmed = view.confirmed_access_program

      next =
        if view.standard_access? and requested != "Standard", do: label.("Standard") <> " NEXT"

      if requested && requested == confirmed do
        [next, label.(requested) <> " REQ/CONF"]
      else
        [
          next,
          if(requested, do: label.(requested) <> " REQ"),
          if(confirmed, do: label.(confirmed) <> " CONF")
        ]
      end
    end

    defp join_badges(labels), do: labels |> Enum.reject(&is_nil/1) |> Enum.join(" · ")

    defp priority_label(mode) when mode in ["flex", "fast", "ultrafast"], do: String.upcase(mode)
    defp priority_label(_mode), do: nil

    @doc false
    @spec chrome_interval(state :: TUI.t()) :: pos_integer() | nil
    def chrome_interval(%TUI{overlay: overlay}) when not is_nil(overlay), do: nil

    def chrome_interval(state) do
      {identity, metadata} = header_parts(state)
      area = panes(state).transcript
      width = max(area.width - 2, 0)
      width = max(width - Width.of(header_badges(state, width)), 0)
      if area.height > 0 and Responsive.header_scrolling?(identity, metadata, width), do: 250
    end

    defp header_parts(state) do
      provider = ModelSpec.provider(state.conversation.model) || "unknown"

      model =
        ModelSpec.model_id(state.conversation.model) || state.conversation.model || "unknown"

      effort = state.conversation.reasoning_effort

      # Identity answers where the agent can act and which session to resume.
      # Keep it stationary: sending it through the metadata ticker hid that
      # context precisely when the terminal had the least room for it.
      identity =
        ["lemieux (v#{Lemieux.version()})", place(state), name(state)]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" · ")

      metadata = Enum.join([provider, model, "effort #{effort}"], " · ")
      {" " <> identity, metadata}
    end

    @doc false
    @spec status_pages(state :: TUI.t()) :: [{[atom()], String.t()}]
    def status_pages(%TUI{overlay: overlay}) when not is_nil(overlay), do: []

    def status_pages(state) do
      if status_line(state) == Status do
        area = panes(state).status

        if area.height > 0 and area.width > 0,
          do: Status.pages(status_snapshot(state, area), area.width),
          else: []
      else
        []
      end
    end

    # Short enough to leave the header room for the session and the model,
    # long enough for a typical `~/code/project`.
    @place_columns 32

    @doc """
    The session's working directory as the header and the terminal title show
    it, or `nil` before a session has said where it runs. See `directory/3`,
    and `printable/1` for what happens to a control character in it.
    """
    @spec place(state :: TUI.t()) :: String.t() | nil
    def place(%TUI{references: %{cwd: cwd} = references}) when is_binary(cwd) and cwd != "" do
      # System.user_home/0 synchronizes with the VM's shared :init process.
      # Asking on every frame stalled rendering under CI load; setup reads it
      # once, and hydration preserves that screen-local value.
      home = Map.get(references, :home)
      directory(printable(cwd), home && printable(home), @place_columns)
    end

    def place(_state), do: nil

    @doc """
    `text` with every control character drawn as `?`, as `ls` draws one, and
    any byte that is not UTF-8 the same way.

    A directory's name may hold anything but `/` and NUL, escape sequences
    included, and the working directory is now written into the header and,
    through OSC 0, into the terminal's title. `Lemieux.Terminal` strips the
    C0 controls from a title but not the C1 ones (U+0080–U+009F), and some
    terminals act on those — U+009C is the string terminator — so a crafted
    directory name could end the title early and send what followed to the
    terminal as commands.
    """
    @spec printable(text :: String.t()) :: String.t()
    def printable(text) when is_binary(text) do
      text
      |> String.replace_invalid("?")
      |> String.replace(~r/[\x{00}-\x{1f}\x{7f}-\x{9f}]/u, "?")
    end

    @doc "Display multiline results with line breaks intact and other controls made visible."
    @spec printable_lines(text :: String.t()) :: String.t()
    def printable_lines(text) do
      text
      |> String.replace("\t", "  ")
      |> String.split("\n")
      |> Enum.map_join("\n", &printable/1)
    end

    @doc """
    `path` for a person to recognise in at most `columns` columns.

    The home directory is `~`, as a shell prompt writes it. A path still too
    long has every directory but the last shortened to its first letter, as
    fish's prompt does — `~/Documents/work/lemieux` becomes `~/D/w/lemieux` —
    and one longer still is the last directory alone, after `…/`: the last
    name is the one a person knows a project by.
    """
    @spec directory(path :: String.t(), home :: String.t() | nil, columns :: pos_integer()) ::
            String.t()
    def directory(path, home, columns) when is_binary(path) and is_integer(columns) do
      homed = homed(path, home)

      cond do
        Width.of(homed) <= columns -> homed
        Width.of(shortened(homed)) <= columns -> shortened(homed)
        true -> "…/" <> Path.basename(homed)
      end
    end

    defp homed(path, home) when is_binary(home) and home not in ["", "/"] do
      cond do
        path == home -> "~"
        String.starts_with?(path, home <> "/") -> "~" <> String.replace_prefix(path, home, "")
        true -> path
      end
    end

    defp homed(path, _home), do: path

    defp shortened(path) do
      case String.split(path, "/") do
        [only] ->
          only

        parts ->
          {leading, [last]} = Enum.split(parts, -1)
          Enum.map_join(leading, "/", &initial/1) <> "/" <> last
      end
    end

    # `~` and the empty root stay as they are; a hidden directory keeps its
    # dot, so `.config` is `.c` rather than a bare `.`.
    defp initial("." <> rest) when rest != "", do: "." <> String.first(rest)
    defp initial(name), do: String.first(name) || ""

    # `/name` wins over the derived one, and only here: what it changes is
    # the caption on a screen. `Lemieux.ID.Shorthand` is explicit that the
    # handle `--resume` takes has to stay something any build recomputes from
    # the id, so `perform/2` says so when it takes the override.
    @doc false
    @spec name(TUI.t()) :: String.t() | nil
    def name(%TUI{appearance: %{name: name}}) when is_binary(name), do: name
    def name(%TUI{id: id}) when is_binary(id), do: Shorthand.of(id)
    def name(_state), do: nil

    # Both dimensions lose the pane's border.
    @doc false
    @spec inner(integer()) :: pos_integer()
    def inner(size), do: max(size - 2, 1)

    defp scrollback(0, _theme), do: []

    defp scrollback(offset, theme),
      do: [
        %Block.Title{
          content: scrollback_title(offset),
          position: :bottom,
          alignment: :center,
          style: %Style{fg: theme.voices.notice}
        }
      ]

    @doc false
    @spec scrollback_title(non_neg_integer()) :: String.t()
    def scrollback_title(offset), do: " ↓ #{offset} lines below · click for latest "

    # On the rail rather than in the transcript, because it is true of this
    # frame and not something that was said: a row in `:lines` would repeat
    # on every resize, and a notice that scrolled away would be missed.
    defp layout_notice(nil), do: []

    defp layout_notice(reason),
      do: [
        %Block.Title{
          content: " layout: #{reason} · drawn as shipped ",
          position: :bottom,
          alignment: :left
        }
      ]

    @doc false
    @spec rich_rows(TUI.line(), pos_integer(), Theme.t()) :: list()
    def rich_rows(line, width, theme), do: RichText.lines([line], width, theme)

    @doc false
    @spec row_renderer(TUI.t(), pos_integer()) :: (TUI.line(), pos_integer() -> list())
    def row_renderer(state, width) do
      theme = theme(state)

      case state.terminal.row_cache do
        %{width: ^width, theme: ^theme, rows: cached} ->
          fn line, row_width -> Map.get(cached, line) || rich_rows(line, row_width, theme) end

        _other ->
          fn line, row_width -> rich_rows(line, row_width, theme) end
      end
    end

    # Two, because one is not always enough — `reading 3 read-only
    # investigations (30.1 KB) · waiting for the model (6s)` is seventy columns
    # before the label reaches it — and clipping the phase off the right-hand
    # edge clips the only part that is news. The cap is there because the rows
    # come out of the transcript's own height: a live row free to grow would
    # take the conversation with it.
    @live_rows 2

    # What the turn is doing, drawn under everything it has said so far, or
    # nothing between turns — where `finish_processing/1`'s summary rule takes
    # its place. It is a row of the pane rather than an entry in `:lines`
    # because it is not something that was said: it is rewritten on every tick,
    # and a transcript keeping the ghosts of it would be one sentence repeated
    # four times a second. Drawn after the window rather than inside it for a
    # second reason — `Lemieux.TUI.Selection` names rows by how many are newer
    # than them, and a row appearing and vanishing at the newest end would move
    # every selection and every scroll position with it.
    defp live_layout(state, pane) do
      width = inner(pane.width)
      activity = activity_rows(state, width)
      live = activity ++ steer_rows(state, width)
      remaining = max(inner(pane.height) - length(live), 0)

      # Reserve the separator with the live strip so it never becomes a
      # selectable row or pushes the last operation out of a tiny pane.
      if activity != [] and state.lines != [] and remaining >= 2,
        do: {remaining - 1, true, live},
        else: {remaining, false, live}
    end

    defp activity_gap(false, _rows), do: []
    defp activity_gap(true, []), do: []

    defp activity_gap(true, rows) do
      # A trailing newline or a spacer at the scroll boundary already
      # provides the gap. Look at the visible row after wrapping.
      if Enum.any?(List.last(rows).spans, &(String.trim(&1.content) != "")),
        do: [Line.new([])],
        else: []
    end

    defp steer_rows(%{tools: %{pending_steer: nil}}, _width), do: []

    defp steer_rows(%{tools: %{pending_steer: %{text: text}}} = state, width) do
      [{:steer, :pending, text}]
      |> RichText.lines(width, theme(state))
      |> Enum.take(3)
    end

    defp activity_rows(state, width) do
      case Activity.line(activity(state)) do
        nil ->
          []

        text ->
          [{:activity, Activity.spinner(state.turn.frame), text}]
          |> RichText.lines(width, theme(state))
          |> Enum.take(@live_rows)
      end
    end

    defp selected(%TUI{selection: nil}, view), do: view.rows

    defp selected(%TUI{selection: selection}, view),
      do: Selection.highlight(selection, view, @selection_style)

    defp input_widgets(state, area),
      do: [{input(state, area.width), area} | placeholder_widgets(state, area)]

    defp input(state, width) do
      %Textarea{
        state: state.input,
        wrap_mode: :word_or_glyph,
        cursor_style: cursor_style(state),
        block: %Block{
          title: title(state.conversation),
          titles: TaskPanel.title(state, width),
          borders: [:all],
          border_type: :rounded
        }
      }
    end

    # The textarea puts its own placeholder after the cursor cell. Draw the
    # hint over that cell so its first letter aligns with typed text; keep the
    # textarea as the sole owner of the actual editor value and cursor motion.
    defp placeholder_widgets(state, %Rect{width: width, height: height} = area)
         when width > 2 and height > 2 do
      if ExRatatui.textarea_get_value(state.input) == "",
        do: empty_placeholder(state, area),
        else: []
    end

    defp placeholder_widgets(_state, _area), do: []

    defp empty_placeholder(%TUI{resume: %{startup_status: :failed}} = state, area) do
      style = %Style{fg: theme(state).text.plain, modifiers: [:bold]}
      text = Line.new([Span.new(placeholder(state), style: style)])

      placeholder_widget(text, area)
    end

    defp empty_placeholder(state, area) do
      {first, rest} = String.next_grapheme(placeholder(state))
      hint_style = %Style{fg: theme(state).text.plain, modifiers: [:dim]}

      first_style =
        if state.terminal.cursor_blink.visible?, do: cursor_style(state), else: hint_style

      text =
        Line.new([
          Span.new(first, style: first_style),
          Span.new(rest, style: hint_style)
        ])

      placeholder_widget(text, area)
    end

    defp placeholder_widget(text, area),
      do: [{%Paragraph{text: [text], wrap: true}, Takeover.inner(area)}]

    # Reversed rather than painted when there is no accent to paint it in —
    # the mono theme — because black on the terminal's own background is a
    # cursor nobody can find.
    defp cursor_style(%TUI{resume: %{startup_status: :failed}}), do: %Style{}

    defp cursor_style(%TUI{terminal: %{cursor_blink: %{visible?: false}}}),
      do: %Style{}

    defp cursor_style(%TUI{} = state), do: cursor_style(accent(state))
    defp cursor_style(nil), do: %Style{modifiers: [:reversed]}

    # Black on a light accent and white on a dark one: black on the light
    # palette's blue was 3.3:1, and on `/color blue` 2.2:1.
    defp cursor_style(accent),
      do: %Style{fg: if(Colour.light?(accent), do: :black, else: :white), bg: accent}

    # The prompt says what the next line will be taken as.
    defp title(%Conversation{asking: asking}) when is_binary(asking), do: " answer "
    defp title(%Conversation{approvals: [_call | _rest]}), do: " approve? "
    defp title(_conversation), do: " message "

    defp placeholder(%TUI{resume: %{startup_status: :loading}}),
      do: "Starting session... type ahead; Enter queues it"

    defp placeholder(%TUI{resume: %{startup_status: :failed}}),
      do: "Session could not start · /model NAME or /provider NAME tries again · /quit"

    defp placeholder(%TUI{resume: %{down: down}}) when not is_nil(down),
      do: "The session stopped · Enter resumes it · /new starts another"

    defp placeholder(%TUI{conversation: %Conversation{question: %{options: options}}})
         when options != [],
         do: "type 1-#{length(options)}, or a different answer"

    defp placeholder(%TUI{
           conversation: %Conversation{asking: nil, approvals: [%{name: name} | _rest]}
         }),
         do: "y runs #{name} · n [reason] refuses it"

    defp placeholder(state) do
      case followup(state) do
        nil -> "ask, or say what to change"
        suggestion -> "#{suggestion} · tab"
      end
    end

    # The guess at what comes next, offered only between turns and only into an
    # empty box: mid-turn it would describe work still happening, and over typed
    # text it would hint at a prompt nobody is writing. Model-backed hints
    # arrive asynchronously, so rendering can read either source locally.
    @doc false
    @spec followup(TUI.t()) :: String.t() | nil
    def followup(%TUI{turn: %{started_at: nil, signals: signals}} = state) do
      cond do
        state.status.suggest_prompt -> Suggestions.offered(state)
        ExRatatui.textarea_get_value(state.input) == "" -> followups(state).suggest(signals)
        true -> nil
      end
    end

    def followup(_state), do: nil

    defp followups(state), do: Followup.module(state.status.followups)

    # The row belongs to whichever module the host asked for; what is left here is
    # turning a turn into the snapshot that module is given. Rects come back clamped
    # to the area, because the obvious mistake in writing a status line — placing a
    # widget at `y: 0`, because that is where it goes *within* the row — would erase
    # the transcript.
    defp status(state, area) do
      module = status_line(state)

      state
      |> status_snapshot(area)
      |> module.render(area)
      |> Enum.map(fn {widget, rect} -> {widget, Status.confine(rect, area)} end)
    end

    defp status_snapshot(state, area) do
      draft = String.trim(ExRatatui.textarea_get_value(state.input))

      Status.new(
        Map.to_list(activity(state)) ++
          [
            width: area.width,
            scroll_frame: Chrome.frame(state),
            page_anchor: state.terminal.status_rotation.anchor,
            height: area.height,
            theme: theme(state),
            accent: accent(state),
            conversation: state.conversation,
            compact_at: state.status.compact_at,
            name: name(state),
            draft?: draft != "",
            command?: String.starts_with?(draft, "/"),
            queued?: state.history.queued != [],
            queued_count: length(state.history.queued),
            revising: state.history.revising,
            feedback: if(state.terminal.feedback, do: state.terminal.feedback.text),
            resuming?: state.resume.busy?,
            exiting?: not is_nil(state.exit_armed),
            permission: Policy.label(state),
            requests: state.session_view.requests,
            request_cap: state.session_view.request_cap,
            throughput: Turn.rate(state.session_view.throughput),
            mcp_connecting: MCPStatus.connecting(state)
          ]
      )
    end

    # The turn as both readers of it want it: the transcript's live row, and the
    # snapshot a host's status line is handed. One function, because two would
    # eventually disagree about which phase the clock belongs to.
    defp activity(state) do
      %{
        busy?: state.conversation.busy?,
        # `nil` until a turn has started, which is every screen before the
        # first prompt and every test that builds a turn by hand. The word
        # the label always was is the right thing to fall back to.
        label: state.turn.label || "Processing",
        elapsed: elapsed(state),
        frame: state.turn.frame,
        phase: status_phase(state),
        delegation: state.turn.delegation
      }
    end

    # The phase with its clock already read: `render/2` runs at frame rate, and the
    # clock is this struct's — a host's module has no way to reach the same one, so
    # a phase carrying a raw timestamp would be one nobody else could time.
    defp status_phase(%TUI{turn: %{phase: nil}}), do: nil

    defp status_phase(%TUI{turn: %{phase: phase}} = state) do
      elapsed_ms = max(state.clock.() - phase.since, 0)

      %{
        kind: phase.kind,
        detail: phase.detail,
        for: div(elapsed_ms, 1_000),
        elapsed_ms: elapsed_ms
      }
    end

    @doc false
    @spec elapsed(TUI.t()) :: non_neg_integer()
    def elapsed(%TUI{turn: %{started_at: nil}}), do: 0
    def elapsed(state), do: max(div(state.clock.() - state.turn.started_at, 1_000), 0)
    # The rows the pane can give the transcript: its height less the border,
    # less what the live row is spending, which the scrollback arithmetic
    # cannot also hand to the transcript.
    @doc false
    @spec visible(TUI.t()) :: non_neg_integer()
    def visible(state), do: visible(state, transcript_pane(state))

    # Keep the row count fixed as the bottom rail appears or disappears.
    # Gaining a row at offset zero made one Page Down stop one row early and
    # moved a selection under a stationary pointer at the scroll boundary.
    @doc false
    @spec visible(TUI.t(), Rect.t()) :: non_neg_integer()
    def visible(state, %Rect{} = pane), do: elem(live_layout(state, pane), 0)
  end
end
