if Code.ensure_loaded?(ExRatatui.Widgets.SlashCommands) do
  defmodule Lemieux.TUI.CommandCatalog do
    @moduledoc """
    Projects the permitted command registry into quick choices, search and help.

    Only the empty query has a shorter list. An exact name or alias wins over
    prefix matches from any source. Identity is the resolved module, so a host
    replacing a name never inherits the original command's controls or examples.
    """

    alias ExRatatui.Widgets.SlashCommands
    alias ExRatatui.Widgets.SlashCommands.Command, as: Candidate
    alias Lemieux.Conversation
    alias Lemieux.Conversation.Command
    alias Lemieux.ModelSpec

    @quick [
      Command.Model,
      Command.Resume,
      Command.Plan,
      Command.Team,
      Command.Diff,
      Command.Tools,
      Command.Context,
      Command.Help
    ]
    @groups ~w(Model Session Planning Changes Tools Context Activity Memory Appearance Diagnostics Feedback Help Host Skills)
    @sources ~w(Project Personal Claude Codex Agents System Plugins --skill-dir)

    @doc "Link sibling destinations from the permitted registry, without inventing slash names."
    @spec link(definitions :: [map()]) :: [map()]
    def link(definitions) do
      by_group =
        definitions
        |> Enum.reject(&(&1.guide.group == "Host"))
        |> grouped()
        |> Enum.group_by(& &1.guide.group)

      fast = Enum.find(definitions, &(&1.module == Command.Fast))

      Enum.map(definitions, fn item ->
        siblings =
          for sibling <- Map.get(by_group, item.guide.group, []),
              sibling.module not in [item.module, Command.Fast],
              do: "/" <> sibling.name

        shortcut = if fast && item.module == Command.Priority, do: syntax(fast)
        Map.merge(item, %{related: siblings, shortcut: shortcut})
      end)
    end

    @doc "Only show subcommands the host allows, including in shorthand syntax and examples."
    @spec describe(item :: map(), policy :: Conversation.command_policy()) :: map()
    def describe(%{subcommands: [_ | _]} = item, policy) do
      allowed =
        Enum.filter(item.subcommands, fn {_, action} ->
          Conversation.command_decision(policy, action) == :allow
        end)

      if allowed == item.subcommands do
        item
      else
        guide = Map.drop(item.guide, [:syntax, :example])
        %{item | guide: guide, subcommands: allowed}
      end
    end

    def describe(item, _), do: item

    @doc "Builds a single snapshot for both tab navigation and the visible list."
    @spec menu([map()], String.t(), map()) :: map()
    def menu(definitions, value, state) do
      {:command, prefix} = SlashCommands.parse(value)
      chosen = Map.get(state, :command_tab, "Quick")
      {commands, skills} = Enum.split_with(definitions, &(&1.tab == "All commands"))
      sources = skills |> Enum.map(& &1.tab) |> Enum.uniq() |> Enum.sort_by(&rank(@sources, &1))
      quick = quick(commands, state.conversation)
      tabs = if prefix == "" and quick != [], do: ["Quick"], else: []
      tabs = tabs ++ ["All commands" | sources]

      {selected, items} =
        if prefix == "" do
          browse(quick, commands, skills, tabs, chosen)
        else
          search(definitions, prefix, tabs, chosen)
        end

      %{
        matches: Enum.map(items, &completion(&1, prefix, state)),
        tabs: tabs,
        tab: selected,
        rows:
          if(prefix == "" and selected != "All commands",
            do: max(length(quick), 8),
            else: min(max(length(items), 8), 12)
          )
      }
    end

    defp quick(commands, conversation) do
      contextual =
        cond do
          conversation.approvals != [] -> [Command.Approve]
          conversation.busy? -> [Command.Cancel]
          true -> []
        end

      by_module = Map.new(commands, &{&1.module, &1})
      # Append the contextual action so a newly pending call cannot move
      # a choice under the cursor.
      Enum.flat_map(@quick ++ contextual, fn module -> List.wrap(by_module[module]) end)
    end

    defp browse(quick, commands, skills, tabs, chosen) do
      tab = if chosen in tabs, do: chosen, else: hd(tabs)

      case tab do
        "Quick" -> {tab, quick}
        "All commands" -> {tab, browse_commands(commands)}
        tab -> {tab, skills |> Enum.filter(&(&1.tab == tab)) |> by_name()}
      end
    end

    # /fast toggles immediately. Present it with the tier picker while
    # browsing, preserving the original command for search and typed input.
    defp browse_commands(commands) do
      if Enum.any?(commands, &(&1.module == Command.Priority)),
        do: commands |> Enum.reject(&(&1.module == Command.Fast)) |> grouped(),
        else: grouped(commands)
    end

    @doc "Keep related actions together in the full list and in help."
    @spec grouped(definitions :: [map()]) :: [map()]
    def grouped(definitions) do
      Enum.sort_by(definitions, fn command ->
        position = Enum.find_index(@quick, &(&1 == command.module)) || length(@quick)
        {rank(@groups, command.guide.group), position, String.downcase(command.name)}
      end)
    end

    defp rank(order, key), do: Enum.find_index(order, &(&1 == key)) || {length(order), key}

    defp by_name(definitions), do: Enum.sort_by(definitions, &String.downcase(&1.name))

    defp search(definitions, prefix, tabs, chosen) do
      names =
        definitions
        |> Enum.map(&struct!(Candidate, Map.take(&1, [:name, :aliases, :description])))
        |> SlashCommands.match_commands(prefix)
        |> MapSet.new(& &1.name)

      matches = definitions |> Enum.filter(&MapSet.member?(names, &1.name)) |> by_name()
      {exact, others} = Enum.split_with(matches, &exact?(&1, prefix))
      tab = matching_tab(exact, matches, tabs, chosen)

      visible =
        if tab == "All commands",
          do: exact ++ others,
          else: Enum.filter(exact ++ others, &(&1.tab == tab))

      {tab, visible}
    end

    defp matching_tab([exact | _], _, _, _), do: exact.tab
    defp matching_tab([], [], tabs, chosen), do: if(chosen in tabs, do: chosen, else: hd(tabs))

    defp matching_tab([], matches, _, chosen) do
      sources = Enum.uniq(Enum.map(matches, & &1.tab))

      cond do
        chosen in sources -> chosen
        length(sources) == 1 -> hd(sources)
        true -> "All commands"
      end
    end

    defp exact?(item, prefix), do: String.downcase(prefix) in [item.name | item.aliases]

    defp completion(item, prefix, state) do
      intent = item.guide.intent
      arguments? = intent == :input or (intent == :choose and choices?(item.module, state))
      suffix = if arguments?, do: " ", else: ""
      submit? = not arguments? and (intent != :act or exact?(item, prefix))

      %{
        command: item,
        label: "/#{item.name} — #{item.description}",
        value: "/#{item.name}#{suffix}",
        opens_arguments?: arguments?,
        submit?: submit?,
        action: action(item, arguments?, submit?)
      }
    end

    defp choices?(Command.Effort, state), do: state.catalog.efforts != []
    defp choices?(Command.Provider, state), do: state.catalog.providers != []
    defp choices?(Command.Model, state), do: state.catalog.model_choices != []
    defp choices?(_, _), do: true

    defp action(%{guide: %{intent: :input}}, _, _), do: "Add details"
    defp action(_, true, _), do: "Choose"
    defp action(_, _, false), do: "Fill only"
    defp action(%{guide: %{intent: :act}}, _, _), do: "Run"
    defp action(%{guide: %{intent: :review}}, _, _), do: "Preview"
    defp action(_, _, _), do: "Open"

    @doc "The current option in a value picker, when it is offered."
    @spec current_index(state :: map(), value :: String.t(), choices :: [map()]) ::
            non_neg_integer()
    def current_index(state, value, choices) do
      current = current(state, value)
      Enum.find_index(choices, &(&1.value == value <> (current || ""))) || 0
    end

    defp current(state, "/model "), do: ModelSpec.model_id(state.conversation.model)
    defp current(state, "/provider "), do: ModelSpec.provider(state.conversation.model)
    defp current(state, "/effort "), do: state.conversation.reasoning_effort
    defp current(state, "/theme "), do: state.appearance.theme && state.appearance.theme.name

    defp current(state, value) when value in ["/color ", "/colour "] do
      case state.appearance.colour do
        nil -> "default"
        colour when is_atom(colour) -> Atom.to_string(colour)
        _ -> nil
      end
    end

    defp current(_, _), do: nil

    @doc "Keep a short cue next to an empty argument prepared by a picker."
    @spec field(definitions :: [map()], value :: String.t()) :: map() | nil
    def field(definitions, value) do
      with ["/" <> name, argument] <- String.split(value, " ", parts: 2),
           item when is_map(item) <- Enum.find(definitions, &(name in [&1.name | &1.aliases])) do
        field_guide(item, argument)
      else
        _ -> nil
      end
    end

    defp field_guide(%{module: Command.Memory} = item, ""),
      do: cue(item, "TEXT", "Prefer short updates", "Personal instruction · across projects")

    defp field_guide(%{module: Command.Memory} = item, scope)
         when scope in ["--project ", "project "],
         do:
           cue(
             item,
             "--project TEXT",
             item.guide[:example],
             "Project instruction · shared if committed"
           )

    defp field_guide(%{module: Command.Review} = item, "commit "),
      do:
        cue(item, "commit REF", "commit HEAD", "Send one commit’s diff to the model for review.")

    defp field_guide(%{module: Command.Review} = item, "range "),
      do:
        cue(
          item,
          "range BASE..HEAD",
          "range main..HEAD",
          "Send the diff between two revisions to the model."
        )

    defp field_guide(%{guide: %{intent: :input}} = item, ""), do: item
    defp field_guide(%{module: Command.Export} = item, ""), do: item
    defp field_guide(_, _), do: nil

    defp cue(item, syntax, example, note),
      do: %{item | guide: %{syntax: syntax, example: example, note: note}}

    @doc "A narrow menu label. The full description stays searchable in the guide."
    @spec label(item :: map()) :: String.t()
    def label(item), do: item.guide[:label] || item.description

    @doc "Build the exact syntax, including the slash, for a command or skill."
    @spec syntax(item :: map()) :: String.t()
    def syntax(item), do: String.trim_trailing("/#{item.name} #{item.guide[:syntax]}")

    @doc "A worked command line, or nil when the bare invocation is the example."
    @spec example(item :: map()) :: String.t() | nil
    def example(item), do: if(item.guide[:example], do: "/#{item.name} #{item.guide.example}")
  end
end
