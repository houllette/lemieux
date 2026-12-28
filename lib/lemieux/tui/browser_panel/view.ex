if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.BrowserPanel.View do
    @moduledoc false
    alias ExRatatui.Style
    alias ExRatatui.Text.{Line, Span}
    alias ExRatatui.Widgets.{Paragraph, TextInput}
    alias Lemieux.TUI
    alias Lemieux.TUI.{BrowserForm, Responsive, Screen, Takeover}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    def render(%{modal: %{draft: nil}}, panes) do
      area = Takeover.area(panes, 3)

      Takeover.frame(area, " Browser ") ++
        [{%Paragraph{text: "Checking browser…"}, Takeover.tray_inner(area)}]
    end

    def render(%{modal: modal} = state, panes) do
      theme = Screen.theme(state)
      g = geometry(modal, panes)
      {_, label, _, hint} = Enum.at(g.rows, modal.index)
      status = modal.original.status
      colour = if status.state == :ready, do: theme.children.ok, else: theme.text.muted

      rows =
        g.rows
        |> Enum.slice(g.start, g.list.height)
        |> Enum.with_index(g.start)
        |> Enum.map(fn {row, i} -> line(row, i == modal.index, g.list.width, theme) end)

      Takeover.frame(g.area, title(modal, g)) ++
        [
          text(g.status, "Current · " <> status.message, colour),
          {%Paragraph{text: rows, wrap: false}, g.list},
          text(
            g.hint,
            modal.notice || hint,
            if(modal.notice, do: theme.children.warn, else: theme.text.muted)
          ),
          text(g.help, help(modal, g.help.width), theme.text.muted)
        ] ++ controls(modal, label, g, theme)
    end

    defp title(modal, g) do
      edited = if modal.original.choice != modal.draft, do: " · edited", else: ""
      total = length(g.rows)
      position = if g.list.height < total, do: " · #{modal.index + 1}/#{total}", else: ""
      " Browser#{position}#{edited} "
    end

    defp controls(%{edit: %{input: input}}, label, g, theme) do
      widget = %TextInput{
        state: input,
        placeholder: label,
        style: %Style{fg: theme.voices.you},
        cursor_style: %Style{modifiers: [:reversed]}
      }

      [{widget, g.controls}]
    end

    defp controls(%{token: token}, _, g, theme) when not is_nil(token),
      do: [text(g.controls, "Applying…", theme.voices.activity)]

    defp controls(modal, _, g, theme) do
      {apply, save} = labels(g.controls.width)

      primary = [text(g.apply, apply, theme.voices.you)]
      if modal.save?, do: primary ++ [text(g.save, save, theme.voices.you)], else: primary
    end

    defp labels(width) when width < 32, do: {"[a] Session", "[s] Save"}
    defp labels(width) when width < 42, do: {"[a] Session", "[s] Save default"}
    defp labels(_width), do: {"[a] Apply to session", "[s] Save as default"}

    defp help(%{edit: edit}, width) when not is_nil(edit) do
      if width < 42,
        do: "Enter set · Esc cancel",
        else: "Enter set · Ctrl-U clear · Esc cancel edit"
    end

    defp help(_, width) when width < 42, do: "↑↓ Move · Enter edit · Esc close"
    defp help(_, _), do: "↑↓ Move · Enter change · Esc discard and close"

    defp line({_, label, value, _}, selected, width, theme) do
      label = if width >= 39, do: String.pad_trailing(label, 15), else: label <> " "
      prefix = if selected, do: "› ", else: "  "

      colour =
        case value do
          "On" -> theme.children.ok
          "Off" -> theme.text.muted
          _ -> theme.children.name
        end

      %Line{
        style: %Style{bg: if(selected, do: theme.blocks.code_bg)},
        spans: [
          %Span{content: prefix, style: %Style{fg: theme.voices.you}},
          %Span{content: label, style: %Style{modifiers: if(selected, do: [:bold], else: [])}},
          %Span{
            content:
              Responsive.fit(
                String.slice(value, 0, width + 1),
                max(0, width - String.length(label) - 2)
              ),
            style: %Style{fg: colour}
          }
        ]
      }
    end

    defp text(rect, value, colour),
      do:
        {%Paragraph{
           text: Responsive.fit(value, rect.width),
           wrap: false,
           style: %Style{fg: colour}
         }, rect}

    @doc false
    @spec geometry(modal :: map(), panes :: map()) :: map()
    def geometry(modal, panes) do
      rows = BrowserForm.rows(modal)
      area = Takeover.area(panes, length(rows) + 6)
      inner = Takeover.tray_inner(area)
      status = if inner.height >= 5, do: 1, else: 0
      help = if inner.height >= 4, do: 1, else: 0
      hint = if inner.height >= 3, do: 1, else: 0
      list_height = max(1, inner.height - status - help - hint - 1)
      list = Takeover.rows(inner, status, list_height)
      start = max(0, min(modal.index - div(list.height, 2), length(rows) - list.height))
      controls = Takeover.rows(inner, status + list_height + hint, 1)
      split = if modal.save?, do: div(inner.width, 2), else: inner.width

      %{
        rows: rows,
        area: area,
        list: list,
        start: start,
        status: Takeover.rows(inner, 0, status),
        hint: Takeover.rows(inner, status + list_height, hint),
        help: Takeover.rows(inner, inner.height - help, help),
        controls: controls,
        apply: %{controls | width: split},
        save: %{controls | x: controls.x + split, width: controls.width - split}
      }
    end
  end
end
