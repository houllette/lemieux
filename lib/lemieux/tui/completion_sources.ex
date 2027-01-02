# Slash choice generation is separate from the editor and frame callback. The
# caller supplies the current text and cached catalog/reference data; this module
# does not read the filesystem or mutate the native textarea during a render.
if Code.ensure_loaded?(ExRatatui.Widgets.SlashCommands) do
  defmodule Lemieux.TUI.CompletionSources do
    @moduledoc "Produces slash, model, tool and path choices from TUI state snapshots."

    alias Lemieux.CLI.SessionIndex
    alias Lemieux.Conversation
    alias Lemieux.Conversation.Command, as: ConversationCommand
    alias Lemieux.Extensions.Workspace.Skill
    alias Lemieux.ModelSpec
    alias Lemieux.Reference
    alias Lemieux.TUI.ApprovalReview
    alias Lemieux.TUI.CommandCatalog
    alias Lemieux.TUI.ModelChoices
    alias Lemieux.TUI.TeamModelChoices
    alias Lemieux.TUI.Theme

    # Match Reference's opening boundary without consuming it: completing inside
    # `(@lib/` must keep the parenthesis, while emails and escaped @ stay prose.
    # The path may still be incomplete (including an unclosed quoted path).
    @path_reference ~r/(?<![^\s(\[{<'"`])(@(?:"[^"\n]*"?|\S*))$/

    # A directory of five thousand generated files should not become a list
    # rebuilt behind the bounded menu on every keystroke.
    @path_limit 50

    @doc "Returns the completion choices for the current editor text and cached picker context."
    @spec matches(String.t(), map()) :: [map()]
    def matches(value, state) do
      # The command's own name and its argument are two questions, and
      # answering both in one `cond` put this function over Credo's
      # complexity bar as the command list grew.
      if Regex.match?(~r/^\s*\/[^\s]*$/, value),
        do: command_menu(state, value).matches,
        else: arguments(state, value)
    end

    @dynamic [
      ConversationCommand.Provider,
      ConversationCommand.Model,
      ConversationCommand.Fast,
      ConversationCommand.Effort,
      ConversationCommand.Color,
      ConversationCommand.Theme,
      ConversationCommand.Tools,
      ConversationCommand.MCP,
      ConversationCommand.Resume
    ]

    # Only the resolved command may supply an argument menu. In particular,
    # a host can shadow /model without inheriting the provider's catalog.
    defp arguments(state, "/" <> rest = value) do
      [name | _] = String.split(rest, ~r/\s+/, parts: 2)
      module = ConversationCommand.find(state.conversation.commands, name)

      cond do
        is_nil(module) ->
          path_completions(state, value)

        not permitted?(module, state) ->
          []

        module in @dynamic ->
          permitted(argument_completions(state, value), state, module, value)

        module in [
          ConversationCommand.AgentMemory,
          ConversationCommand.Team,
          ConversationCommand.Approve,
          ConversationCommand.Deny
        ] ->
          permitted(command_completions_for(state, value), state, module, value)

        true ->
          custom_arguments(state, value)
      end
    end

    defp arguments(state, value), do: path_completions(state, value)

    defp permitted?(module, state),
      do: Conversation.command_decision(state.command_policy, module.spec().action) == :allow

    # Ask only shipped, pure parsers about the concrete value. Host callbacks
    # need not be safe to invoke while drawing the editor. A denied exact
    # value must never make a longer match the new default on Enter.
    defp permitted(choices, state, module, value) do
      conversation = %{state.conversation | busy?: false}

      {allowed, denied} =
        Enum.split_with(choices, fn choice ->
          [_, args] = String.split(choice.value, " ", parts: 2)

          case module.parse(args, conversation) do
            [action] -> Conversation.command_decision(state.command_policy, action) == :allow
            _ -> false
          end
        end)

      query = value |> String.trim() |> String.downcase()

      if Enum.any?(denied, &(String.downcase(String.trim(&1.value)) == query)),
        do: [],
        else: Enum.map(allowed, &Map.put(&1, :picker, module))
    end

    defp argument_completions(state, "/provider " <> _rest = value),
      do: value_completions(state.catalog.providers, value, "/provider ")

    defp argument_completions(state, "/model " <> _rest = value) do
      choices = ModelChoices.completions(state.catalog.model_choices, value, state.model_tab)
      access = Map.get(state, :requested_access_program)
      if access, do: annotate_access(choices, state.conversation.model, access), else: choices
    end

    defp argument_completions(state, "/fast " <> _rest = value) do
      choices =
        if state.catalog.fast_modes == [], do: [], else: ["on", "off" | state.catalog.fast_modes]

      offered_in_order(choices, value, "/fast ")
    end

    # Effort levels run from least to most, which is the only order in which
    # `minimal` next to `high` means anything.
    defp argument_completions(state, "/effort " <> _rest = value),
      do: offered_in_order(state.catalog.efforts, value, "/effort ")

    # A fixed list, not a catalog: what this screen can draw is decided here
    # rather than discovered, so there is nothing to merge in.
    defp argument_completions(state, "/color " <> _rest = value),
      do: accent_completions(state, value, "/color ")

    defp argument_completions(state, "/colour " <> _rest = value),
      do: accent_completions(state, value, "/colour ")

    defp argument_completions(state, "/theme " <> _rest = value),
      do:
        Theme.names(state.themes)
        |> value_completions(value, "/theme ")
        |> Enum.map(&Map.put(&1, :preview, :theme))

    defp argument_completions(_state, "/tools " <> _rest), do: []

    defp argument_completions(_state, "/mcp " <> _rest), do: []

    defp argument_completions(state, "/resume " <> _rest = value),
      do: resume_completions(state, value)

    defp argument_completions(state, value), do: custom_arguments(state, value)

    # A command with a `completions/2` of its own — `/approve`, or a host's —
    # is asked before the `@` picker, which is what every other argument
    # falls through to.
    defp custom_arguments(state, value) do
      case command_completions_for(state, value) do
        [] -> path_completions(state, value)
        completions -> completions
      end
    end

    defp annotate_access(choices, model, access) do
      current = "/model " <> ModelSpec.model_id(model)

      Enum.map(choices, fn
        %{value: ^current, label: label} = choice ->
          %{choice | label: "#{label} · last requested #{access}"}

        choice ->
          choice
      end)
    end

    defp command_completions_for(state, "/" <> rest = value) do
      with [name, typed] <- String.split(rest, ~r/\s+/, parts: 2),
           module when not is_nil(module) <-
             ConversationCommand.find(state.conversation.commands, name),
           true <- Code.ensure_loaded?(module) and function_exported?(module, :completions, 2) do
        command_arguments(module, state, name, typed, value)
      else
        _none -> []
      end
    end

    defp command_completions_for(_state, _value), do: []

    defp command_arguments(module, state, name, typed, _value)
         when module in [ConversationCommand.Approve, ConversationCommand.Deny],
         do: ApprovalReview.choices(state.conversation.approvals, name, typed)

    defp command_arguments(ConversationCommand.Team, state, name, typed, value) do
      case String.split(typed, ~r/\s+/u, parts: 2) do
        [verb, query] when verb in ["lead", "model"] and not state.conversation.busy? ->
          team_models(state, target(verb), query, "/#{name} #{verb} ")

        _ ->
          ConversationCommand.Team.completions(typed, state.conversation)
          |> value_completions(value, "/#{name} ")
          |> Enum.flat_map(&team_argument(state, &1))
      end
    end

    defp command_arguments(ConversationCommand.AgentMemory = module, state, name, typed, value) do
      for item <-
            value_completions(module.completions(typed, state.conversation), value, "/#{name} ") do
        if String.starts_with?(item.label, "reindex"),
          do: Map.put(item, :submit?, item.label == typed),
          else: item
      end
    end

    defp command_arguments(module, state, name, typed, value),
      do: value_completions(module.completions(typed, state.conversation), value, "/#{name} ")

    defp team_models(state, target, query, prefix) do
      if TeamModelChoices.available?(state, target) do
        state.catalog
        |> TeamModelChoices.matches(target, query, state.command_policy)
        |> team_rows(query, prefix)
      else
        []
      end
    end

    # A qualified name pins the provider. If a route disappears mid-entry,
    # a gateway with that name as a suffix must not receive the next task.
    # Fill partial IDs first so the user sees the exact model before applying it.
    defp team_rows(choices, query, prefix) do
      typed = query |> String.trim() |> String.downcase()
      qualified? = String.contains?(typed, ":")

      for choice <- choices, not qualified? or String.starts_with?(choice.search, typed) do
        Map.merge(choice, %{
          value: prefix <> choice.value,
          submit?: not qualified? or typed == choice.search
        })
      end
    end

    # Enter on the subcommand opens the model list. Only a second choice
    # selects a route, just as Enter on /model opens its arguments.
    defp team_argument(state, %{label: verb} = item) when verb in ["lead", "model"] do
      if TeamModelChoices.available?(state, target(verb)),
        do: [Map.merge(item, %{value: item.value <> " ", opens_arguments?: true})],
        else: []
    end

    defp team_argument(_state, item), do: [item]
    defp target("lead"), do: :lead
    defp target("model"), do: :model

    defp accent_completions(state, value, prefix),
      do:
        ["default" | state.accent_names]
        |> value_completions(value, prefix)
        |> Enum.map(&Map.put(&1, :preview, :accent))

    @commands_tab "All commands"

    @doc "Return the source tabs from the same permitted definitions as completion."
    @spec command_tabs(state :: map(), value :: String.t()) :: map() | nil
    def command_tabs(state, value) do
      case command_menu(state, value) do
        %{tabs: [_], matches: []} -> nil
        menu -> Map.take(menu, [:tabs, :tab, :rows])
      end
    end

    @doc false
    @spec command_menu(state :: map(), value :: String.t()) :: map()
    def command_menu(state, value),
      do: CommandCatalog.menu(command_definitions(state), value, state)

    # The conversation's registry — host commands included — and then the
    # skills, which are data rather than modules and merge after: a skill
    # can never take a command's name. Each carries the tab it is listed
    # under (`command_tabs/2`).
    @doc "Lists visible slash commands and skills under the host command policy."
    @spec command_definitions(map()) :: [map()]
    def command_definitions(state) do
      builtins = Conversation.commands(state.conversation, state.command_policy)
      reserved = reserved_names(state.conversation)

      skills =
        state.skills
        |> Enum.map(fn skill ->
          %{
            name: Skill.qualified_name(skill),
            module: nil,
            guide: %{
              group: "Skills",
              intent: :input,
              syntax: "GOAL",
              note: "Describe the task. Sending the skill starts a model turn."
            },
            aliases: [],
            description: skill_description(skill),
            accepts_arguments?: true,
            tab: skill_tab(skill)
          }
        end)
        |> Enum.reject(&MapSet.member?(reserved, &1.name))

      CommandCatalog.link(Enum.map(builtins, &definition/1)) ++ skills
    end

    defp definition(spec) do
      guide =
        spec.guide ||
          %{
            group: "Host",
            intent: if(spec.accepts_arguments?, do: :input, else: :act),
            note: "This command is supplied by the current host."
          }

      spec |> Map.put(:tab, @commands_tab) |> Map.put(:guide, guide)
    end

    @doc "A hidden or denied command cannot be replaced with a skill of the same name."
    @spec reserved_names(conversation :: Conversation.t()) :: MapSet.t()
    def reserved_names(conversation) do
      conversation.commands
      |> Enum.flat_map(fn module ->
        spec = module.spec()
        [spec.name | Map.get(spec, :aliases, [])]
      end)
      |> MapSet.new()
    end

    # Where a skill came from, as a tab. The sources are the ones
    # `Lemieux.Extensions.Workspace.Discovery` records; a bundled skill is
    # lmx's own and sits with its commands, and a personal root is named for
    # the harness whose directory it is in (`~/.claude/skills` is "Claude"),
    # which is the distinction the person asked for. A source this build does
    # not know — `Skill.read/2` records the bare `:workspace` — is the
    # repository's.
    defp skill_tab(%Skill{source: {:bundled, _root}}), do: @commands_tab
    defp skill_tab(%Skill{source: {:repository, _root}}), do: "Project"
    defp skill_tab(%Skill{source: {:skill_dir, _root}}), do: "--skill-dir"
    defp skill_tab(%Skill{source: {:plugin, _id}}), do: "Plugins"
    defp skill_tab(%Skill{source: {:system, _root}}), do: "System"
    defp skill_tab(%Skill{source: {:personal, root}}), do: personal_tab(root)
    defp skill_tab(%Skill{}), do: "Project"

    defp personal_tab(root) when is_binary(root) do
      case root |> Path.dirname() |> Path.basename() do
        ".lmx" -> "Personal"
        ".claude" -> "Claude"
        ".codex" -> "Codex"
        ".agents" -> "Agents"
        other -> other |> String.trim_leading(".") |> String.capitalize()
      end
    end

    defp personal_tab(_root), do: "Personal"

    # Rank exact names and prefixes ahead of other matches. Effort and fast
    # choices keep their supplied order, and resume stays newest first.
    defp value_completions(values, value, prefix) do
      query = value |> String.replace_prefix(prefix, "") |> String.downcase() |> String.trim()

      values
      |> ranked(query)
      |> Enum.map(&%{label: &1, value: prefix <> &1})
    end

    defp offered_in_order(values, value, prefix) do
      query = value |> String.replace_prefix(prefix, "") |> String.downcase() |> String.trim()

      values
      |> Enum.filter(&String.contains?(String.downcase(&1), query))
      |> Enum.sort_by(&(String.downcase(&1) != query))
      |> Enum.map(&%{label: &1, value: prefix <> &1})
    end

    # Alphabetical, except that a name already typed in full outranks the
    # longer ones merely containing it. These menus match on substring and
    # Enter takes the highlighted row, so without this `/color gray` and Enter
    # sets the accent to `dark_gray` — a command that did something other than
    # what it says. Case-insensitive throughout, so a capital does not sort a
    # name above every lowercase one.
    defp ranked(values, query) do
      values
      |> Enum.filter(&String.contains?(String.downcase(&1), query))
      |> Enum.sort_by(fn value ->
        down = String.downcase(value)

        cond do
          down == query -> {0, down}
          String.starts_with?(down, query) -> {1, down}
          true -> {2, down}
        end
      end)
    end

    defp resume_completions(_state, command) when command in ["/resume all", "/resume --all"],
      do: []

    defp resume_completions(state, "/resume " <> query) do
      query = query |> String.downcase() |> String.trim()

      sessions = state.resume.sessions
      names = Enum.frequencies_by(sessions, &SessionIndex.shorthand/1)

      # Never turn a literal session ID into a match on another preview.
      if Enum.any?(sessions, &(String.downcase(&1.id) == query)) do
        []
      else
        candidates =
          for session <- sessions,
              session.id != state.id,
              label = SessionIndex.label(session),
              String.contains?(String.downcase(label), query),
              do: {session, label}

        candidates
        |> Enum.sort_by(fn {session, _} ->
          String.downcase(SessionIndex.shorthand(session)) != query
        end)
        |> Enum.map(fn {session, label} -> resume_choice(session, label, names) end)
      end
    end

    defp resume_choice(session, label, names) do
      name = SessionIndex.shorthand(session)

      if names[name] > 1,
        do: %{label: "#{session.id} · #{label}", value: "/resume #{session.id}"},
        else: %{label: label, value: "/resume #{name}"}
    end

    # Relative to the session's working directory, because that is what the
    # session resolves a reference against. Reads nothing: the listing was
    # taken when the reference last named a different directory, by `edited/1`,
    # which is on the key path rather than the render path.
    defp path_completions(%{references: %{cwd: nil}}, _value), do: []

    defp path_completions(state, value) do
      case typed_path(value) do
        {:reference, path} -> offered(state, value, path)
        _other -> []
      end
    end

    @doc """
    Identifies a reference or command path at the end of the draft.
    Composer and the menu parse the same suffix to keep the directory
    listing and its query in sync.
    """
    @spec typed_path(String.t()) :: {:reference | :argument, String.t()} | nil
    # @NAME selects a teammate. Avoid both the file/MCP lookup on each
    # edit and a path completion silently replacing the query on Enter.
    def typed_path("/team " <> _), do: nil

    def typed_path(value) do
      case Regex.run(@path_reference, value, capture: :all_but_first) do
        [reference] -> {:reference, reference}
        nil -> command_path(value)
      end
    end

    @doc """
    What a typed `@` reference searches for in the file index, or `nil`
    when it should list a directory instead: nothing typed yet, or a path
    ending in `/`, which asks to look inside it.
    """
    @spec fuzzy_query(String.t()) :: String.t() | nil
    def fuzzy_query(reference) do
      query =
        reference
        |> String.replace_prefix("@", "")
        |> String.trim_leading(~s("))
        |> String.trim_trailing(~s("))

      if query == "" or String.ends_with?(query, "/"), do: nil, else: query
    end

    @doc "Returns the directory part of a typed path or reference."
    @spec directory(String.t()) :: String.t()
    def directory(path), do: path |> split_reference() |> elem(0)

    defp command_path("/mcp add " <> path), do: {:argument, path}
    defp command_path(_value), do: nil

    # Prefer cached FileIndex and ResourceIndex matches for this query.
    # Fall back to the directory listing if neither has matches.
    defp offered(%{references: %{fuzzy: %{query: path} = fuzzy}} = state, value, path) do
      head = String.replace_suffix(value, path, "")

      files =
        Enum.map(
          fuzzy.matches,
          &%{label: &1, value: head <> Reference.render(&1) <> " ", submit?: false}
        )

      resources =
        Enum.map(
          Map.get(fuzzy, :resources, []),
          &%{label: resource_label(&1), value: head <> &1.reference <> " ", submit?: false}
        )

      case fuzzy_offers(path, files, resources) do
        [] -> listing(state, value, path)
        offers -> offers
      end
    end

    defp offered(state, value, path), do: listing(state, value, path)

    # A colon already typed is somebody reaching for a server's resource, so
    # those come first; otherwise the files do, as before resources existed.
    defp fuzzy_offers(path, files, resources) do
      if String.contains?(path, ":"), do: resources ++ files, else: files ++ resources
    end

    defp resource_label(%{label: label, name: name}) when is_binary(name) and name != "",
      do: label <> " — " <> name

    defp resource_label(%{label: label}), do: label

    defp listing(state, value, path) do
      {directory, query} = split_reference(path)

      if state.references.directory == directory do
        head = String.replace_suffix(value, path, "")

        state.references.entries
        |> Enum.filter(&offerable?(&1.name, query))
        |> Enum.take(@path_limit)
        |> Enum.map(&path_completion(&1, directory, head))
      else
        []
      end
    end

    # Prefix rather than the substring match the other sources use: a path is typed
    # left to right, and `@ex` matching every file with an `ex` anywhere in it
    # buries the one being typed. Dotfiles stay hidden until a dot is typed, for the
    # reason a shell hides them.
    defp offerable?(name, "" = _query), do: not String.starts_with?(name, ".")

    defp offerable?(name, query),
      do: String.starts_with?(String.downcase(name), String.downcase(query))

    defp path_completion(%{name: name, type: :directory}, directory, head) do
      %{
        label: name <> "/",
        # The trailing slash goes inside the quotes when there are quotes, so
        # what lands on the line is one reference rather than a quoted name
        # with a stray separator after it.
        value: head <> Reference.render(joined(directory, name) <> "/"),
        # Keeps the menu open so a second Tab descends into it rather than
        # sending a half-written path.
        opens_arguments?: true
      }
    end

    defp path_completion(%{name: name}, directory, head),
      do: %{
        label: name,
        value: head <> Reference.render(joined(directory, name)) <> " ",
        submit?: false
      }

    defp split_reference(~s(@") <> rest),
      do: rest |> String.trim_trailing(~s(")) |> split_path()

    defp split_reference("@" <> rest), do: split_path(rest)

    # A command argument arrives without the sigil the clauses above strip.
    defp split_reference(path), do: split_path(path)

    defp split_path(path) do
      case String.split(path, "/") do
        [query] -> {"", query}
        parts -> {parts |> Enum.drop(-1) |> Enum.join("/"), List.last(parts)}
      end
    end

    defp joined("", name), do: name
    defp joined(directory, name), do: directory <> "/" <> name

    defp skill_description(%Skill{argument_hint: nil, description: description}), do: description

    defp skill_description(%Skill{argument_hint: hint, description: description}),
      do: "#{hint} — #{description}"
  end
end
