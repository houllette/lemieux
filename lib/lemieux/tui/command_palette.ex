if Code.ensure_loaded?(ExRatatui.Widgets.List) do
  defmodule Lemieux.TUI.CommandPalette do
    @moduledoc """
    The slash menu shares the command registry and the composer's cursor.
    Rows select. Only the labeled action runs a choice. Wide terminals get a
    separate inspector, while short ones keep the next action under the list.
    """
    alias ExRatatui.Text.{Line, Span}
    alias ExRatatui.Widgets.{Block, Clear, Paragraph, Tabs}
    alias ExRatatui.Widgets.List, as: Menu
    alias Lemieux.Conversation.Command
    alias Lemieux.TUI

    alias Lemieux.TUI.{
      CommandCatalog,
      CompletionMenu,
      Responsive,
      Screen,
      Takeover,
      Width,
      WizardStyle
    }

    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.Wizard.Input

    @doc false
    @spec render(state :: TUI.t(), menu :: map(), panes :: map()) :: list()
    def render(_, %{matches: [], tabs: [_]}, _), do: []

    def render(state, menu, panes) do
      if CompletionMenu.fits?(panes.transcript, true), do: widgets(state, menu, panes), else: []
    end

    defp widgets(state, menu, panes) do
      g = geometry(state, menu, panes)
      look = WizardStyle.for_state(state)
      area = g.area
      tabs = window(menu.tabs, menu.tab, area.width - 2)

      header = %Tabs{
        titles: tabs,
        selected: Enum.find_index(tabs, &(&1 == menu.tab)),
        divider: "│",
        highlight_style: %{look.focus | modifiers: [:bold, :underlined]},
        style: look.hint
      }

      [
        {%Clear{}, area},
        {header, %{area | x: area.x + 1, width: area.width - 2, height: 1}},
        {choices(menu, g, look), g.list}
      ] ++ inspect_choice(state, g, look) ++ footer(state, g, look)
    end

    # Native Tabs clips the trailing tabs. Keep the selected source in view
    # and resolve clicks from these exact labels, even for wide source names.
    defp window(tabs, selected, width) do
      index = Enum.find_index(tabs, &(&1 == selected)) || 0
      {before, [active | rest]} = Enum.split(tabs, index)
      {left, budget} = fit_tabs(Enum.reverse(before), width - Width.of(active) - 2)
      {right, _} = fit_tabs(rest, budget)
      Enum.reverse(left) ++ [active | right]
    end

    defp fit_tabs(tabs, width) do
      Enum.reduce_while(tabs, {[], width}, fn tab, {shown, space} = acc ->
        remaining = space - Width.of(tab) - 3
        if remaining >= 0, do: {:cont, {shown ++ [tab], remaining}}, else: {:halt, acc}
      end)
    end

    defp geometry(state, menu, %{transcript: pane, input: input}) do
      total = length(menu.matches)
      index = if total > 0, do: min(state.command_index, total - 1), else: 0
      height = min(pane.height, menu.rows + 4)
      y = if pane.y >= input.y + input.height, do: pane.y, else: pane.y + pane.height - height
      area = %{pane | y: y, height: height}
      footer? = height >= 5
      list_height = height - if(footer?, do: 2, else: 1)

      width =
        if pane.width >= 74 and list_height >= 6,
          do: min(38, div(pane.width * 43, 100)),
          else: area.width

      list = %{area | y: y + 1, width: width, height: list_height}
      detail = %{list | x: list.x + width, width: area.width - width}
      count = list.height - 2
      start = min(max(index - count + 2, 0), max(total - count, 0))
      start = min(start, index)

      %{
        area: area,
        tab: menu.tab,
        list: list,
        detail: detail,
        count: count,
        start: start,
        current: Enum.at(menu.matches, index),
        index: index,
        total: total,
        footer: Takeover.rows(area, 1 + list_height, 1)
      }
    end

    defp choices(menu, g, look) do
      items = menu.matches |> Enum.slice(g.start, g.count)
      noun = if menu.tab in ["Quick", "All commands"], do: "commands", else: "skills"
      title = if g.total == 0, do: " no matches ", else: " #{noun} #{g.index + 1}/#{g.total} "
      above = g.start
      below = g.total - g.start - length(items)

      more =
        Enum.reject([if(above > 0, do: "↑ #{above}"), if(below > 0, do: "↓ #{below}")], &is_nil/1)

      overflow =
        if more == [],
          do: [],
          else: [
            %Block.Title{
              position: :bottom,
              alignment: :right,
              content: " #{Enum.join(more, " · ")} "
            }
          ]

      %Menu{
        block: %{WizardStyle.block(title, look) | titles: overflow},
        items:
          if(items == [],
            do: ["No matching #{noun}"],
            else: Enum.map(items, &item(&1.command, g, look))
          ),
        selected: if(items != [], do: g.index - g.start),
        highlight_symbol: "› ",
        highlight_style: look.focus,
        scroll_padding: 0
      }
    end

    defp item(command, g, look) do
      width = g.list.width - 4
      name = Responsive.fit("/" <> command.name, width)
      detail = if g.detail.width > 0, do: group(command), else: compact_label(command)
      gap = max(min(15, div(width, 2)) - Width.of(name), 2)
      tail = Responsive.fit(detail, width - Width.of(name) - gap)

      Line.new([
        Span.new(name, style: look.text),
        Span.new(String.duplicate(" ", gap) <> tail, style: look.hint)
      ])
    end

    defp compact_label(%{module: Command.Model}), do: "Switch model"
    defp compact_label(%{module: Command.Resume}), do: "Find a previous session"
    defp compact_label(%{module: Command.Plan}), do: "Plan in read-only chat"
    defp compact_label(%{module: Command.Team}), do: "Set up or inspect a team"
    defp compact_label(%{module: Command.Diff}), do: "Browse local changes"
    defp compact_label(%{module: Command.Tools}), do: "Manage session tools"
    defp compact_label(%{module: Command.Context}), do: "Inspect context usage"
    defp compact_label(%{module: Command.Help}), do: "Find commands and keys"
    defp compact_label(command), do: command.description

    defp group(%{module: nil, tab: "All commands"}), do: "Bundled"
    defp group(%{module: nil, tab: tab}), do: tab
    defp group(command), do: command.guide.group

    defp inspect_choice(_state, %{detail: %{width: 0}}, _look), do: []
    defp inspect_choice(_state, %{current: nil}, _look), do: []

    defp inspect_choice(state, %{current: %{command: item}, detail: area}, look) do
      block = WizardStyle.block(" #{group(item)} ", look)
      width = area.width - 4
      item = CommandCatalog.describe(item, TUI.Choices.command_policy(state))
      rows = detail_rows(state, item, width, look)

      [
        {%Paragraph{
           block: %{block | padding: {1, 1, 0, 0}},
           text: Enum.take(rows, area.height - 2)
         }, area}
      ]
    end

    @doc "Details for the highlighted command in the palette and the help browser."
    @spec detail_rows(
            state :: TUI.t(),
            item :: map(),
            width :: pos_integer(),
            look :: WizardStyle.t()
          ) :: [Line.t()]
    def detail_rows(state, item, width, look) do
      current = fact(state, item)
      example = CommandCatalog.example(item)
      aliases = Enum.map_join(item.aliases, "  ", &("/" <> &1))
      related = Enum.join(Map.get(item, :related, []), " ")

      [
        {CommandCatalog.syntax(item), look.focus},
        {current, look.answer},
        {item.description, look.text},
        {"", look.text},
        {item.guide.note, look.text},
        {if(example, do: "Try  " <> example), look.prompt},
        {if(aliases != "", do: "Also  " <> aliases), look.hint},
        {if(item[:shortcut], do: "Shortcut " <> item.shortcut), look.answer},
        {if(related != "", do: "Related " <> related), look.hint}
      ]
      |> Kernel.++(forms(item, look))
      |> Enum.reject(fn {text, _} -> is_nil(text) end)
      |> Enum.flat_map(fn {text, style} ->
        Wrap.wrap([{TUI.Screen.printable(text), style}], max(width, 1))
      end)
    end

    defp forms(%{forms: [_ | _] = forms} = item, look) do
      extra = Enum.reject(forms, &String.contains?(item.guide[:syntax] || "", &1))

      if extra == [],
        do: [],
        else: [{"", look.text}, {"Arguments", look.focus} | Enum.map(extra, &{&1, look.text})]
    end

    defp forms(_, _), do: []

    defp fact(state, %{module: Command.Model}) do
      count = length(state.catalog.models)
      "#{state.conversation.model} · #{count} #{if count == 1, do: "model", else: "models"}"
    end

    defp fact(state, %{module: Command.Effort}),
      do: "Current · #{state.conversation.reasoning_effort}"

    defp fact(state, %{module: Command.Provider}), do: "Current · #{state.conversation.model}"
    defp fact(state, %{module: Command.Theme}), do: "Current · #{TUI.Screen.theme(state).name}"

    defp fact(state, %{module: m}) when m in [Command.Approve, Command.Deny],
      do: "#{length(state.conversation.approvals)} waiting"

    defp fact(_state, %{module: Command.Plan}), do: "Read-only · uses model"
    defp fact(_state, %{module: Command.Review}), do: "Uses model · report is local"
    defp fact(_state, %{module: Command.Diff}), do: "Local · no model request"
    defp fact(_state, %{module: Command.Shell}), do: "Shared with your next message"
    defp fact(_state, %{module: Command.Init}), do: "Uses model · may edit AGENTS.md"
    defp fact(_state, %{module: Command.Usage}), do: "Provider account request"
    defp fact(_state, %{module: Command.Feedback}), do: "Local · review before saving"
    defp fact(_state, %{module: nil} = item), do: group(item) <> " skill · uses model"
    defp fact(_, _), do: nil

    defp footer(_, %{footer: %{height: 0}}, _), do: []

    defp footer(_, %{current: nil, footer: rect}, look),
      do: [{%Paragraph{text: "Edit your search · Esc clear", style: look.hint}, rect}]

    defp footer(state, g, look) do
      label = "[#{Input.submit_label(state)} #{g.current.action}]"
      button = %{g.footer | width: min(Width.of(label), g.footer.width)}
      tips = %{g.footer | x: button.x + button.width, width: g.footer.width - button.width}
      context = if g.detail.width == 0, do: fact(state, g.current.command)

      hint = footer_hint(state, g, context)

      [
        {%Paragraph{text: label, style: look.primary}, button},
        {%Paragraph{text: Responsive.fit(hint, tips.width), style: look.hint}, tips}
      ]
    end

    defp footer_hint(_, %{tab: "Quick", detail: %{width: 0}}, context),
      do: if(context, do: "  Shift-Tab all · " <> context, else: "  Shift-Tab all")

    defp footer_hint(_, _, context) when is_binary(context), do: "  " <> context

    defp footer_hint(state, _, _),
      do:
        "  #{Input.complete_label(state)} fill · Shift-Tab switch · #{Input.dismiss_label(state)} clear"

    @picker_titles %{
      Command.Model => "Model",
      Command.Provider => "Provider",
      Command.Effort => "Effort",
      Command.Fast => "Faster service",
      Command.AgentMemory => "Memory",
      Command.Approve => "Approve",
      Command.Deny => "Deny",
      Command.Resume => "Session",
      Command.Team => "Team"
    }

    @doc "Name the concrete action of the current argument, including fill-only choices."
    @spec value_title(state :: TUI.t(), choice :: map() | nil, tabs :: list()) :: String.t() | nil
    def value_title(state, %{preview: _}, _) do
      label = if state.appearance.no_color, do: "NO_COLOR", else: "Preview"
      " #{label} · #{Input.submit_label(state)} apply · #{Input.dismiss_label(state)} cancel "
    end

    def value_title(state, %{picker: module} = item, tabs)
        when is_map_key(@picker_titles, module) do
      action = "#{Input.submit_label(state)} #{verb(item)}"

      hint =
        cond do
          tabs != [] -> "Shift-Tab routes"
          Map.get(item, :submit?) == false -> "#{Input.dismiss_label(state)} clear"
          true -> "#{Input.complete_label(state)} fill"
        end

      " #{@picker_titles[module]} · #{action} · #{hint} "
    end

    def value_title(_, _, _), do: nil

    defp verb(%{submit?: false}), do: "fill only"
    defp verb(%{opens_arguments?: true}), do: "choose"
    defp verb(%{picker: Command.Resume}), do: "resume"
    defp verb(%{picker: Command.Approve}), do: "approve"
    defp verb(%{picker: Command.Deny}), do: "deny"
    defp verb(%{picker: Command.AgentMemory, label: "reindex" <> _}), do: "run"
    defp verb(%{picker: Command.AgentMemory}), do: "inspect"
    defp verb(_), do: "select"

    @doc "An argument example stays visible while a required field is empty."
    @spec field(state :: TUI.t(), item :: map(), panes :: map()) :: list()
    def field(state, item, %{transcript: pane, input: input}) do
      look = WizardStyle.for_state(state)
      width = max(pane.width - 2, 1)
      note = Wrap.wrap([{Screen.printable(item.guide.note), look.text}], width)

      example =
        case CommandCatalog.example(item) do
          nil -> []
          text -> Wrap.field({"Try  ", look.answer}, {Screen.printable(text), look.answer}, width)
        end

      rows = note ++ example
      height = min(min(length(rows) + 2, 8), pane.height)
      y = if pane.y >= input.y + input.height, do: pane.y, else: pane.y + pane.height - height
      area = %{pane | height: height, y: y}

      if height >= 3,
        do: [
          {%Clear{}, area},
          {%Paragraph{
             block: WizardStyle.block(" #{CommandCatalog.syntax(item)} ", look),
             text: rows
           }, area}
        ],
        else: []
    end
  end
end
