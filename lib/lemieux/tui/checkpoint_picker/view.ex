if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.CheckpointPicker.View do
    @moduledoc false
    alias ExRatatui.Widgets.{Paragraph, Scrollbar}
    alias Lemieux.Checkpoint.Preview
    alias Lemieux.TUI
    alias Lemieux.TUI.{A2UI, Art, RichText, Screen, Takeover, WizardStyle}
    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.Wizard.{Input, View}

    @doc false
    @spec slider(count :: pos_integer(), available :: pos_integer()) :: term()
    def slider(_, 1), do: nil

    def slider(count, available) do
      field = %{type: "slider", label: "Turns", min: 1, max: available, value: count, step: 1}
      Art.new("form-controls", %{fields: [field], focus: 0, buttons: []})
    end

    # The tree is a bounded overview only. The adjacent, scrollable list
    # always contains every path and reason, wrapped without truncation.
    @doc false
    @spec tree(data :: Preview.t()) :: term()
    def tree(data) do
      paths =
        data.reports
        |> Enum.flat_map(&recorded/1)
        |> Enum.uniq()
        |> Enum.take(25)
        |> Enum.map(&printable/1)

      if length(paths) in 2..24 do
        Art.new("file-tree", %{
          paths: paths,
          walk: false,
          open: A2UI.folders(paths),
          root: "Recorded paths",
          rows: min(16, length(paths) + 4),
          cols: 32
        })
      end
    end

    defp recorded(report) do
      report.restored ++
        report.deleted ++
        report.recheck ++
        Enum.map(report.conflicts ++ report.unrestorable, & &1.path)
    end

    @doc "Lay out the turn selector or file review and decide if confirmation is visible."
    @spec build(state :: TUI.t(), panes :: map()) :: map()
    def build(%{modal: m} = state, panes) do
      area = Takeover.area(panes, height(m))
      inner = Takeover.tray_inner(area)
      look = WizardStyle.for_state(state)
      visible? = inner.width >= 22 and inner.height >= 6

      base = %{
        area: area,
        inner: inner,
        title: title(m.action),
        look: look,
        visible?: visible?,
        items: [],
        offset: 0,
        page: 0,
        last: 0,
        confirm?: false
      }

      if visible?,
        do: content(base, state, m.phase),
        else: %{
          base
          | items: [{nil, %Paragraph{text: "Enlarge · Esc close", style: look.warning}, inner}]
        }
    end

    defp height(%{phase: :select}), do: 9

    defp height(%{phase: :review, preview: data}) do
      count =
        Enum.reduce(data.reports, 0, fn report, total ->
          total + 1 + length(recorded(report)) + length(report.not_undone) +
            length(report.uncertain)
        end)

      min(26, count + 9)
    end

    defp height(_), do: 8

    defp title(:undo), do: "Undo"
    defp title(:redo), do: "Redo"
    defp title({:rewind, _}), do: "Rewind"

    defp content(view, state, :select), do: selection(view, state)
    defp content(view, state, :review), do: review(view, state)

    defp content(view, _, phase) do
      label =
        case phase do
          :loading -> "Reading recorded turns…  Esc cancel"
          :reading -> "Checking saved files…  Esc cancel"
          :committing -> "Applying the reviewed checkpoints…"
        end

      %{view | items: [{nil, %Paragraph{text: label, style: view.look.activity}, view.inner}]}
    end

    defp selection(%{inner: inner, look: look} = view, %{modal: m} = state) do
      actions = [
        down: "[−]",
        up: "[+]",
        enter: "[#{Input.submit_label(state)} Preview]",
        cancel: "[Esc Cancel]"
      ]

      top = inner.height - View.button_height(actions, inner.width)
      selected = Enum.take(m.turns, m.count)

      range =
        if m.count == 1,
          do: "Turn #{hd(selected)}",
          else: "Turn #{hd(selected)} → Turn #{List.last(selected)}"

      text = if inner.width < 28, do: range, else: "#{m.count} of #{length(m.turns)} · #{range}"
      count = {nil, %Paragraph{text: text, style: look.focus}, Takeover.rows(inner, 0, 1)}

      slider =
        {nil, %Paragraph{text: slider_lines(state, inner.width, look)},
         Takeover.rows(inner, 1, 1)}

      hint = m.notice || "← → Change count · newest first. Only recorded files are included."
      lines = Wrap.wrap([{hint, if(m.notice, do: look.warning, else: look.hint)}], inner.width)
      note = {nil, %Paragraph{text: lines}, Takeover.rows(inner, 2, max(top - 2, 0))}

      %{
        view
        | title: "Rewind · Turns",
          items: [count, slider, note] ++ buttons(actions, view, top)
      }
    end

    # The host draws the controls so rebinding and mouse hit targets agree.
    # Take the slider row alone, leaving out the component's sample footer.
    defp slider_lines(%{modal: m} = state, width, look) do
      lines = Art.lines(m.slider, "", width, Screen.theme(state))

      case Enum.find(lines, fn line ->
             Enum.any?(line.spans, &String.contains?(&1.content, "Turns"))
           end) do
        nil ->
          RichText.literal("←  #{m.count}  →", width, look.answer)

        slider ->
          spans = Enum.map(slider.spans, &%{&1 | content: String.replace(&1.content, "│", " ")})
          [%{slider | spans: spans}]
      end
    end

    defp review(%{inner: inner} = view, %{modal: m} = state) do
      reports = m.preview.reports
      {body, sidebar} = split(inner, state)
      lines = Enum.flat_map(reports, &turn(&1, max(body.width - 1, 1), view.look))
      last = max(length(lines) - body.height, 0)
      start = min(m.offset, last)
      confirm? = start == last

      heading =
        if length(reports) == 1, do: "Turn #{hd(reports).turn}", else: "#{length(reports)} turns"

      title = "#{view.title} · #{heading}"
      view = %{view | confirm?: confirm?, page: body.height, offset: start, last: last}
      list = {nil, %Paragraph{text: Enum.slice(lines, start, body.height)}, body}
      page = scrollbar(body, start, length(lines), view.look)
      %{view | title: title, items: [list | page] ++ sidebar ++ footer(m, view)}
    end

    defp split(inner, state) do
      body = Takeover.rows(inner, 0, inner.height - 3)

      if state.modal.tree && inner.width >= 76 && body.height >= 6 do
        width = min(36, div(inner.width, 3))
        rows = Art.lines(state.modal.tree, "", width, Screen.theme(state))
        side = {nil, %Paragraph{text: rows}, %{body | width: width}}
        {%{body | x: body.x + width + 2, width: body.width - width - 2}, [side]}
      else
        {body, []}
      end
    end

    defp turn(report, width, look) do
      operations =
        paths(report.restored, "Restore", look.answer) ++
          paths(report.deleted, "Remove", look.warning) ++
          paths(report.recheck, "Recheck after newer turn", look.activity) ++
          problems(report.conflicts, "Conflict", look.error) ++
          problems(report.unrestorable, "Skipped", look.warning) ++
          problems(report.uncertain, "Partial", look.warning) ++
          problems(report.not_undone, "Excluded", look.warning)

      body =
        if operations == [], do: [[{"No recorded file changes", look.hint}]], else: operations

      heading = [{"Turn #{report.turn}", look.focus}]

      Enum.flat_map([heading | body], fn
        {:reason, text, style} ->
          Wrap.hanging([{text, style}], {"  ↳ ", style}, {"    ", style}, width)

        row ->
          Wrap.preserve(row, width)
      end)
    end

    defp paths(paths, verb, style),
      do: for(path <- paths, do: [{"#{verb}  ", style}, {printable(path), %ExRatatui.Style{}}])

    defp problems(items, label, style) do
      Enum.flat_map(items, fn item ->
        [
          [{"#{label}  ", style}, {printable(item[:path] || item.subject), %ExRatatui.Style{}}],
          {:reason, printable(item.reason), style}
        ]
      end)
    end

    defp printable(path) do
      if String.valid?(path) and Screen.printable(path) == path,
        do: path,
        else: inspect(path, limit: :infinity)
    end

    defp footer(m, %{inner: inner, look: look} = view) do
      primary =
        if view.confirm?, do: {:confirm, "[y #{view.title}]"}, else: {:page_down, "[PgDn More]"}

      back = if m.turns == [], do: [], else: [left: "[← Turns]"]
      actions = [primary] ++ back ++ [cancel: "[Esc Cancel]"]
      start = inner.height - View.button_height(actions, inner.width)

      hint =
        m.notice ||
          if(inner.width < 42,
            do: "Later edits stay.",
            else: "Later edits and chat history are kept."
          )

      lines = Wrap.wrap([{hint, if(m.notice, do: look.warning, else: look.hint)}], inner.width)

      note =
        {nil, %Paragraph{text: lines},
         Takeover.rows(inner, inner.height - 3, max(0, start - (inner.height - 3)))}

      [note | buttons(actions, view, start)]
    end

    defp buttons(actions, view, start) do
      for {action, text, rect} <- View.place_buttons(actions, view.inner, start) do
        style =
          if action in [:confirm, :enter, :page_down],
            do: view.look.primary,
            else: view.look.prompt

        {action, %Paragraph{text: text, style: style}, rect}
      end
    end

    defp scrollbar(area, start, total, look) when total > area.height do
      scroll = %Scrollbar{
        content_length: total,
        position: start,
        viewport_content_length: area.height,
        thumb_style: look.activity,
        track_style: look.border
      }

      [{nil, scroll, %{area | x: area.x + area.width - 1, width: 1}}]
    end

    defp scrollbar(_, _, _, _), do: []

    @doc "Draw the checkpoint view using the same rectangles as pointer input."
    @spec render(view :: map()) :: list()
    def render(view), do: View.render(view.area, " #{view.title} ", view.look, view.items)

    @doc "Resolve a click against visible checkpoint controls, including the final page."
    @spec hit(view :: map(), event :: map()) :: term()
    def hit(view, event), do: View.hit(view.items, event)
  end
end
