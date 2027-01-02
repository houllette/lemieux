if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.CommandHelp do
    @moduledoc "Searchable help for the commands, skills and bindings of this session."

    alias Lemieux.CLI.Help, as: CLIHelp
    alias Lemieux.Conversation.Command.Help, as: HelpCommand
    alias Lemieux.TUI
    alias Lemieux.TUI.{Choices, CommandCatalog, Composer, Inspector, Keys}

    @doc false
    @spec open(state :: TUI.t(), topic :: String.t()) :: TUI.t()
    def open(state, topic) do
      {commands, skills} = state |> Composer.command_definitions() |> Enum.split_with(& &1.module)
      policy = Choices.command_policy(state)
      visible = Enum.map(commands, &CommandCatalog.describe(&1, policy))

      sections = [
        {"Commands", entries(visible)},
        {"Skills", entries(skills)},
        {"Keys", key_help(state.status.keys)},
        {"Links", Enum.map(CLIHelp.links(), &pair/1)}
      ]

      query = topic |> String.trim() |> String.trim_leading("/")
      tab = if Enum.any?(skills, &(&1.name == query)), do: "Skills", else: "Commands"
      Inspector.open(state, "Help", sections, tab: tab, query: query)
    end

    defp entries(definitions) do
      definitions
      |> CommandCatalog.grouped()
      |> Enum.map(fn item ->
        suffix = if item.guide.intent == :input, do: " ", else: ""
        forms = Enum.map(Map.get(item, :subcommands, []), &elem(&1, 0))

        %{
          label: "/" <> item.name,
          aliases: item.aliases,
          summary: CommandCatalog.label(item),
          search:
            Enum.join(
              [item.description, item.guide.group, item.tab, item.guide[:syntax] | forms],
              " "
            ),
          detail: {:command, Map.put(item, :forms, forms)},
          fill: "/" <> item.name <> suffix
        }
      end)
    end

    defp pair({label, text}),
      do: %{label: label, summary: text, detail: [{:focus, label}, {:text, text}]}

    # The screen's own keys, from the table `Lemieux.TUI.Keys` reads — the
    # configured one, so a remapped key is listed where it now is — followed
    # by what the editor and the prompt do that no table maps.
    @editing [
      {"shift-enter", "new line (where the terminal can tell it from enter)"},
      {"@path", "attach a file to the message (tab completes)"},
      {"!command", "run a shell command and share its output"}
    ]

    defp key_help(module) when is_atom(module) and not is_nil(module),
      do: [pair({"Host", "This screen’s keys are mapped by #{inspect(module)}"})]

    defp key_help(keys) do
      table = Keys.to_map(keys || Keys.default())

      bound =
        table
        |> Enum.group_by(fn {_key, action} -> action end, fn {key, _action} -> key end)
        |> Enum.sort_by(fn {action, _keys} -> action_rank(action) end)
        |> Enum.map(fn {action, keys} ->
          labels = keys |> Enum.map(&HelpCommand.key_label/1) |> Enum.uniq() |> Enum.sort()
          {Enum.join(labels, ", "), action_words(action)}
        end)

      Enum.map(bound ++ @editing, &pair/1)
    end

    defp action_rank(action) do
      Enum.find_index(Keys.names(), &(&1 == action)) || length(Keys.names())
    end

    @action_words %{
      "interrupt" => "cancel the turn · twice to quit",
      "submit" => "send",
      "previous" => "previous menu item or history entry",
      "next" => "next menu item or history entry",
      "scroll_up" => "scroll the transcript up",
      "scroll_down" => "scroll the transcript down",
      "page_up" => "page up in a menu or the transcript",
      "page_down" => "page down in a menu or the transcript",
      "cycle_mode" => "switch tabs in a menu or cycle permission modes (--permission-mode ask)",
      "complete" => "complete · queue a message while the agent works",
      "select_queued" => "pick a queued message",
      "revise_queued" => "edit the picked queued message",
      "unstage_queued" => "drop the picked queued message",
      "dismiss" => "clear the input, menus and notices",
      "tasks" => "open background tasks and live logs"
    }

    defp action_words(action),
      do: Map.get_lazy(@action_words, action, fn -> String.replace(action, "_", " ") end)
  end
end
