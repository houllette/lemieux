if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.BrowserPanel.View do
    @moduledoc false
    alias ExRatatui.Style
    alias ExRatatui.Widgets.{Paragraph, TextInput}
    alias Lemieux.TUI
    alias Lemieux.TUI.{BrowserForm, Responsive, Takeover, WizardStyle}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    def render(%{modal: %{draft: nil}} = state, panes) do
      area = Takeover.area(panes, 3)

      look = WizardStyle.for_state(state)

      Takeover.frame(area, WizardStyle.block(" Browser ", look)) ++
        [{%Paragraph{text: "Checking browser…", style: look.activity}, Takeover.tray_inner(area)}]
    end

    def render(%{modal: modal} = state, panes) do
      look = WizardStyle.for_state(state)
      g = geometry(modal, panes)

      if usable?(g) do
        settings(modal, g, look)
      else
        Takeover.frame(g.area, WizardStyle.block(title(modal, g), look)) ++
          [
            {%Paragraph{text: "Enlarge window · Esc back", style: look.warning},
             Takeover.tray_inner(g.area)}
          ]
      end
    end

    defp settings(modal, g, look) do
      {_, label, _, hint} = Enum.at(g.rows, modal.index)
      status = modal.original.status
      colour = if status.state == :ready, do: look.answer, else: look.hint

      rows =
        g.rows
        |> Enum.slice(g.start, g.list.height)
        |> Enum.with_index(g.start)
        |> Enum.map(fn {row, i} -> line(row, i == modal.index, g.list.width, look) end)

      Takeover.frame(g.area, WizardStyle.block(title(modal, g), look)) ++
        [
          text(g.status, "Current · " <> status.message, colour),
          {%Paragraph{text: rows, wrap: false}, g.list},
          text(
            g.hint,
            modal.notice || hint,
            if(modal.notice, do: look.error, else: look.hint)
          ),
          text(g.help, help(modal, g.help.width), look.hint)
        ] ++ controls(modal, label, g, look)
    end

    defp title(modal, g) do
      edited = if modal.original.choice != modal.draft, do: " · edited", else: ""
      total = length(g.rows)
      position = if g.list.height < total, do: " · #{modal.index + 1}/#{total}", else: ""
      " Browser#{position}#{edited} "
    end

    defp controls(%{edit: %{input: input}}, label, g, look) do
      widget = %TextInput{
        state: input,
        placeholder: label,
        style: look.focus,
        cursor_style: %Style{modifiers: [:reversed]}
      }

      [{widget, g.controls}]
    end

    defp controls(%{token: token}, _, g, look) when not is_nil(token),
      do: [text(g.controls, "Applying…", look.activity)]

    defp controls(modal, _, g, look) do
      {apply, save} = labels(g.controls.width)

      primary = [text(g.apply, apply, look.primary)]
      if modal.save?, do: primary ++ [text(g.save, save, look.focus)], else: primary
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

    defp line({_, label, value, _}, selected, width, look) do
      label = if width >= 39, do: String.pad_trailing(label, 15), else: label <> " "
      {prefix, style} = WizardStyle.selection(selected, look)
      colour = if value == "Off", do: look.hint, else: look.answer
      %Paragraph{text: [line]} = WizardStyle.field(prefix <> label, value, width, style, colour)
      line
    end

    defp text(rect, value, style),
      do: {%Paragraph{text: Responsive.fit(value, rect.width), wrap: false, style: style}, rect}

    @doc false
    @spec usable?(geometry :: map()) :: boolean()
    def usable?(g), do: g.controls.height > 0 and g.apply.width >= 11 and g.hint.height > 0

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
