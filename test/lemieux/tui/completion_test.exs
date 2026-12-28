defmodule Lemieux.TUI.CompletionTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.Mouse
  alias ExRatatui.Frame
  alias ExRatatui.Widgets.Block.Title, as: BlockTitle
  alias ExRatatui.Widgets.Tabs
  alias Lemieux.CLI.SessionIndex
  alias Lemieux.Conversation.Command.Builtin
  alias Lemieux.Extensions.Workspace.Skill
  alias Lemieux.ID.Shorthand
  alias Lemieux.Reference
  alias Lemieux.TUI

  @frame %Frame{width: 80, height: 24}

  describe "slash command autocomplete" do
    test "a slash shows known commands and a prefix narrows them" do
      all = tui() |> type("/") |> suggestions()
      assert Enum.any?(all.items, &String.starts_with?(&1, "/help"))
      assert Enum.any?(all.items, &String.starts_with?(&1, "/model"))
      assert Enum.any?(all.items, &String.starts_with?(&1, "/mcp"))
      assert Enum.any?(all.items, &String.starts_with?(&1, "/copy"))

      assert tui()
             |> type("/tools")
             |> suggestions()
             |> Map.fetch!(:items)
             |> Enum.any?(&String.starts_with?(&1, "/tools"))

      only = tui() |> type("/can") |> suggestions()
      assert only.items == ["/cancel — stop the current turn"]
    end

    # A menu nobody can see all of at once is a menu somebody scans, and the
    # order `@commands` happens to be written in is not one anybody can
    # predict. The skills that share a tab with the commands — lmx's own,
    # bundled ones — sort in with the rest rather than after them: a skill is
    # a command to whoever typed the slash, and a second alphabet starting
    # halfway down is worse than no alphabet at all.
    test "commands and the skills on their tab are one alphabetical list" do
      skills = [
        skill("zamboni", "resurface", {:bundled, "/lib/lemieux/priv/skills"}),
        skill("audit", "check", {:bundled, "/lib/lemieux/priv/skills"})
      ]

      state = tui(skills: skills) |> type("/")
      assert tab_row(state) == nil
      [_, total] = Regex.run(~r/\/(\d+)/, suggestions(state).block.title)

      {items, _state} =
        Enum.map_reduce(1..String.to_integer(total), state, fn _, state ->
          menu = suggestions(state)
          {Enum.at(menu.items, menu.selected), press(state, "down")}
        end)

      names = names(items)

      assert names == Enum.sort(names)
      assert "/audit" in names
      assert "/zamboni" in names
      assert "/cancel" in names
    end

    # A machine with skill packs installed for another agent showed dozens of
    # them before the first of lmx's own commands (issue #1). The default tab
    # is lmx's commands and nothing else; each other tab is one place skills
    # came from, named for it.
    test "a bare slash lists lmx's commands; skills wait on tabs named for where they came from" do
      skills = [
        skill("zamboni", "resurface", {:repository, "/repo/.agents/skills"}),
        skill("audit", "check", {:repository, "/repo/.claude/skills"}),
        skill("aws-cdk", "cdk", {:personal, "/home/me/.claude/skills"}),
        skill("aws-iam", "iam", {:personal, "/home/me/.claude/skills"}),
        skill("notes", "mine", {:personal, "/home/me/.lmx/skills"}),
        skill("create-extension", "bundled", {:bundled, "/lib/lemieux/priv/skills"}),
        %{skill("review", "the plugin's", {:plugin, "quality"}) | namespace: "quality"}
      ]

      titles = ["Commands", "Project", "Personal", "Claude", "Plugins"]
      state = tui(skills: skills) |> type("/")
      assert tab_row(state) == {titles, 0}

      names = names(suggestions(state).items)
      assert "/help" in names
      assert "/create-extension" in names

      refute Enum.any?(
               names,
               &(&1 in ["/zamboni", "/audit", "/aws-cdk", "/aws-iam", "/notes", "/quality:review"])
             )

      assert suggestions(state).block.title =~ "commands"
      assert suggestions(state).block.title =~ "shift-tab switches tabs"

      project = press(state, "back_tab")
      assert tab_row(project) == {titles, 1}
      assert names(suggestions(project).items) == ["/audit", "/zamboni"]
      assert suggestions(project).block.title =~ "skills"
      assert typed(project) == "/"

      personal = press(project, "back_tab")
      assert names(suggestions(personal).items) == ["/notes"]

      claude = press(personal, "back_tab")
      assert tab_row(claude) == {titles, 3}
      assert names(suggestions(claude).items) == ["/aws-cdk", "/aws-iam"]
      # One menu height across tabs, as the model picker keeps.
      assert suggestion_rect(claude).height == suggestion_rect(state).height

      plugins = press(claude, "back_tab")
      assert names(suggestions(plugins).items) == ["/quality:review"]
      assert tab_row(press(plugins, "back_tab")) == {titles, 0}
    end

    test "typing a skill's name from the default tab jumps to its tab, and a chosen tab holds while typing" do
      skills = [
        skill("zamboni", "resurface", {:repository, "/repo/.agents/skills"}),
        skill("audit", "check", {:personal, "/home/me/.claude/skills"})
      ]

      titles = ["Commands", "Project", "Claude"]
      jumped = tui(skills: skills) |> type("/zam")
      assert tab_row(jumped) == {titles, 1}
      assert names(suggestions(jumped).items) == ["/zamboni"]
      assert jumped |> press("tab") |> typed() == "/zamboni "

      claude = tui(skills: skills) |> type("/") |> press("back_tab") |> press("back_tab")
      assert tab_row(claude) == {titles, 2}

      narrowed = type(claude, "au")
      assert tab_row(narrowed) == {titles, 2}
      assert names(suggestions(narrowed).items) == ["/audit"]

      # A name nothing anywhere matches: the chosen tab stays, and the menu
      # says so rather than jumping.
      nothing = type(claude, "zzz")
      assert tab_row(nothing) == {titles, 2}
      assert suggestions(nothing).items == ["No matching skills"]
      assert suggestions(nothing).block.title == " no matches "
    end

    test "a slash tab can be clicked, and Esc or a completion puts the menu back on the default" do
      skills = [skill("zamboni", "resurface", {:repository, "/repo/.agents/skills"})]
      state = tui(skills: skills) |> type("/") |> sized()

      {%Tabs{}, area} =
        Enum.find(TUI.render(state, @frame), fn {widget, _rect} -> match?(%Tabs{}, widget) end)

      # "Commands" with a space each side, then the divider: Project starts at 11.
      {:noreply, clicked} =
        TUI.handle_event(%Mouse{kind: "down", button: "left", x: area.x + 12, y: area.y}, state)

      assert clicked.command_tab == "Project"
      assert names(suggestions(clicked).items) == ["/zamboni"]
      assert typed(clicked) == "/"

      completed = clicked |> type("zam") |> press("tab")
      assert typed(completed) == "/zamboni "
      assert completed.command_tab == "Commands"

      # A fresh screen, because the input box is one native widget: an Esc on
      # `clicked` would have emptied it under `completed` too.
      escaped = tui(skills: skills) |> type("/") |> press("back_tab") |> press("esc")
      assert escaped.command_tab == "Commands"
      assert typed(escaped) == ""
    end

    defp skill(name, description, source),
      do: %Skill{
        name: name,
        description: description,
        source: source,
        path: "#{name}.md",
        root: "."
      }

    defp names(items), do: Enum.map(items, &(&1 |> String.split(" — ") |> hd()))

    # The tab row the menu drew, as its titles and the selected index, or nil.
    defp tab_row(state) do
      Enum.find_value(TUI.render(state, @frame), fn
        {%Tabs{titles: titles, selected: selected}, _rect} -> {titles, selected}
        _other -> nil
      end)
    end

    test "/mcp has one completion and no argument menu" do
      state = tui() |> type("/mcp")
      assert suggestions(state).items == ["/mcp — list and manage MCP servers"]
      assert suggestions(tui() |> type("/mcp ")) == nil
    end

    # The regression this is here for: seven visible rows against seventeen
    # commands put `/elixir` below a fold with nothing on screen admitting
    # there was one, and it read as the command having been removed.
    test "Elixir appears above the fold and the menu signals more commands below" do
      state = tui(commands: Builtin.elixir()) |> type("/")
      menu = suggestions(state)
      items = menu.items
      rect = suggestion_rect(state)

      elixir = Enum.find_index(items, &String.starts_with?(&1, "/elixir"))
      assert elixir, "/elixir is missing from the completion list"
      assert elixir < rect.height - 2, "/elixir is below the visible fold"

      assert menu.block.title =~ ~r/completions 1\/\d+/
      assert [%BlockTitle{content: content, position: :bottom}] = menu.block.titles
      assert content =~ "more options below"
    end

    test "completion overflow markers track hidden options above and below" do
      models =
        for number <- 1..30,
            do: "test:choice-#{number |> Integer.to_string() |> String.pad_leading(2, "0")}"

      first = tui(models: models) |> type("/model ")

      assert [%BlockTitle{content: " ↓ 12 more options below ", position: :bottom}] =
               suggestions(first).block.titles

      first_rect = suggestion_rect(first)

      assert painted_row(first, first_rect.y + first_rect.height - 1) =~
               "↓ 12 more options below"

      middle = Enum.reduce(1..20, first, fn _, state -> press(state, "down") end)

      assert suggestions(middle).selected == 16

      assert [
               %BlockTitle{content: " ↑ 4 more options above ", position: :top},
               %BlockTitle{content: " ↓ 8 more options below ", position: :bottom}
             ] =
               suggestions(middle).block.titles

      middle_rect = suggestion_rect(middle)
      assert painted_row(middle, middle_rect.y) =~ "↑ 4 more options above"

      assert painted_row(middle, middle_rect.y + middle_rect.height - 1) =~
               "↓ 8 more options below"

      last = Enum.reduce(1..9, middle, fn _, state -> press(state, "down") end)

      assert [%BlockTitle{content: " ↑ 12 more options above ", position: :top}] =
               suggestions(last).block.titles

      assert last |> press("tab") |> typed() == "/model choice-30"
    end

    test "arguments and ordinary messages do not open command suggestions" do
      assert tui() |> type("hello") |> suggestions() == nil
      assert tui() |> type("/attach myapp") |> suggestions() == nil
    end

    # `/elixir` swaps the catalog for the elixir tool, and a host that shares
    # one session between people refuses that tool by policy. Offering the
    # command anyway advertised something the session could only refuse, and
    # the only way to find out was to run it and read the error.
    test "a command the session's profile can never run is not offered" do
      state = tui(elixir_decision: {:deny, :default_off_shared}, commands: Builtin.elixir())

      state = type(state, "/")
      refute Enum.any?(suggestions(state).items, &String.starts_with?(&1, "/elixir"))
      narrowed = type(state, "el")
      assert typed(narrowed) == "/el"
      assert suggestions(narrowed) == nil
    end

    test "it is still offered when the profile allows the tool" do
      state = tui(elixir_decision: :allow, commands: Builtin.elixir()) |> type("/")

      assert Enum.any?(suggestions(state).items, &String.starts_with?(&1, "/elixir"))
    end

    test "a host command policy hides commands from autocomplete" do
      policy = fn
        :mcp_status -> {:deny, "MCP is disabled by this host"}
        {:attach, nil} -> {:deny, "attach is disabled by this host"}
        _action -> :allow
      end

      suggestions =
        tui(command_policy: policy, commands: Builtin.elixir()) |> type("/") |> suggestions()

      refute Enum.any?(suggestions.items, &String.starts_with?(&1, "/mcp"))
      refute Enum.any?(suggestions.items, &String.starts_with?(&1, "/attach"))
      assert Enum.any?(suggestions.items, &String.starts_with?(&1, "/elixir"))
    end

    test "a host command policy filters help and denies a typed command at dispatch" do
      test = self()

      policy = fn
        :mcp_status ->
          {:deny, "MCP is disabled by this host"}

        {:mcp_add, path} = action ->
          send(test, {:command_policy, action})
          {:deny, "MCP configuration is disabled by this host: #{path}"}

        {:mcp_remove, _name} ->
          {:deny, "MCP configuration is disabled by this host"}

        {:mcp_reconnect, _name} ->
          {:deny, "MCP configuration is disabled by this host"}

        _action ->
          :allow
      end

      help = command(tui(command_policy: policy), "/help")
      lines = for {:lmx, text} <- help.lines, do: text
      assert Enum.any?(lines, &(&1 =~ "/model"))
      refute Enum.any?(lines, &(&1 =~ "/mcp"))

      denied = help |> command("/mcp add mcp.json")

      refute_received {:command_policy, {:mcp_add, _path}}
      assert screen(denied) =~ "MCP is disabled by this host"
    end

    test "attach is authorized independently from the elixir tool command" do
      session = fake_session(snapshot("01SESSION"))

      policy = fn
        {:attach, _target} -> {:deny, "attach is disabled by this host"}
        _action -> :allow
      end

      # Eval.attach/2 asks the session for its delegation context before
      # contacting a node. Inspect only this stand-in's incoming messages.
      trace = :trace.session_create(__MODULE__, self(), [])
      on_exit(fn -> :trace.session_destroy(trace) end)
      1 = :trace.process(trace, session, true, [:receive])

      denied =
        tui(session: session, command_policy: policy, commands: Builtin.elixir())
        |> command("/attach myapp")

      assert screen(denied) =~ "attach is disabled by this host"
      ref = :trace.delivered(trace, session)
      assert_receive {:trace_delivered, ^session, ^ref}
      refute_received {:trace, ^session, :receive, {:"$gen_call", _, :delegation_context}}

      _elixir = denied |> command("/elixir")
      assert_receive {:set_tools, ["elixir", "ask_user"]}
    end

    test "tool switching no longer offers argument submenus" do
      state =
        tui(
          tool_statuses: [
            %{name: "read", source: :local, allowed?: true, enabled?: false},
            %{name: "elixir", source: :local, allowed?: false, enabled?: false}
          ]
        )
        |> type("/tools enable ")

      assert suggestions(state) == nil
    end

    test "up and down move the selection and tab completes without submitting" do
      state = tui() |> type("/co")
      assert suggestions(state).selected == 0
      moved = press(state, "down")
      assert suggestions(moved).selected == 1
      assert suggestions(press(moved, "up")).selected == 0

      completed = press(moved, "tab")
      assert typed(completed) == "/compact"
      assert caret(completed) == {0, 8}
      assert suggestions(completed) == nil
      refute completed.conversation.busy?
    end

    test "escape clears the input and closes suggestions" do
      cleared = tui() |> type("/can") |> press("esc")

      assert typed(cleared) == ""
      assert suggestions(cleared) == nil
    end

    test "provider, provider-scoped model, and effort values are searchable" do
      provider =
        tui(providers: ["anthropic", "openai"])
        |> type("/provider open")

      assert suggestions(provider).items == ["openai"]
      assert provider |> press("tab") |> typed() == "/provider openai"

      model =
        tui(models: ["openai:gpt-5", "openai:o3:mini"])
        |> type("/model o3")

      assert suggestions(model).items == ["o3:mini"]
      assert model |> press("tab") |> typed() == "/model o3:mini"

      effort = tui(efforts: ["default", "low", "high"]) |> type("/effort hi")
      assert suggestions(effort).items == ["high"]
      assert effort |> press("tab") |> typed() == "/effort high"
    end

    test "tools completes directly to its panel command" do
      state = tui() |> type("/too")
      assert suggestions(state).items == ["/tools — manage session tools"]
      assert state |> press("tab") |> typed() == "/tools"
      assert tui() |> type("/tools en") |> suggestions() == nil
    end

    test "resume completions use recent-session labels and exclude the current session" do
      current = %SessionIndex{id: "01SESSION", model: "test:model", preview: "fix current"}
      older = %SessionIndex{id: "02OLDER", model: "openai:gpt-5", preview: "fix tests"}
      state = tui(sessions: [current, older]) |> type("/resume fix")

      assert suggestions(state).items == [SessionIndex.label(older)]

      # Tab leaves the name on the line, not the id: what completion writes is
      # also what a person can write down and type again next week.
      assert state |> press("tab") |> typed() == "/resume #{Shorthand.of("02OLDER")}"
    end

    test "Enter runs a highlighted leaf command and opens commands that take arguments" do
      leaf = tui() |> command("/hel")

      assert typed(leaf) == ""
      assert hd(leaf.history.entries) == "/help"
      assert suggestions(leaf) == nil

      argument =
        tui(models: ["openai:fixture-chat", "openai:fixture:tools"])
        |> type("/mo")
        |> press("enter")

      assert typed(argument) == "/model "
      assert caret(argument) == {0, 7}
      assert suggestions(argument).items == ["fixture-chat", "fixture:tools"]
      assert suggestions(argument).selected == 0
    end
  end

  describe "re-attaching files that changed" do
    # `/refresh` used to be a command, and asking somebody to remember to run
    # it before mentioning a file is asking them to do the harness's job.
    # Typing `@` is the moment a person is thinking about files.
    test "typing @ re-reads what the conversation attached", %{} do
      session = fake_session(snapshot("01SESSION"), refresh: {:ok, 2})
      state = tui(session: session, cwd: File.cwd!(), clock: fn -> 0 end)

      refute_received {:refreshed, _session}

      state = type(state, "@")
      assert_receive {:refreshed, ^session}
      assert state.references.refreshed_at == 0

      # It re-attached something, so it says so — through the same wording
      # the typed command uses.
      assert_receive {:refresh_result, :automatic, {:ok, 2}}
      assert {:noreply, said} = TUI.handle_info({:refresh_result, :automatic, {:ok, 2}}, state)
      assert screen(said) =~ "re-attached 2 changed files"
    end

    # A path is typed one character at a time, and each one would otherwise
    # be a pass over every attachment.
    test "further typing inside the reference does not re-read again" do
      session = fake_session(snapshot("01SESSION"), refresh: {:ok, 0})
      state = tui(session: session, cwd: File.cwd!(), clock: fn -> 0 end)

      state = type(state, "@")
      assert_receive {:refreshed, ^session}
      assert_receive {:refresh_result, :automatic, {:ok, 0}}
      typed = type(%{state | clock: fn -> 1 end}, "mix.e")
      assert typed.references.refreshed_at == 0
      refute_receive {:refreshed, ^session}, 50
    end

    test "the debounce lets it happen again later" do
      session = fake_session(snapshot("01SESSION"), refresh: {:ok, 0})
      clock = fn -> Process.get(:now, 0) end
      state = tui(session: session, cwd: File.cwd!(), clock: clock)

      state = type(state, "@")
      assert_receive {:refreshed, ^session}
      assert_receive {:refresh_result, :automatic, {:ok, 0}}
      Process.put(:now, :timer.seconds(10))
      type(state, "x")
      assert_receive {:refreshed, ^session}
      assert_receive {:refresh_result, :automatic, {:ok, 0}}
    end

    # Nobody asked for it, so "every attached file is current" would be a line
    # about nothing, and a session that got busy in between is not news.
    test "it says nothing when nothing changed, and nothing when it failed" do
      state = tui(session: fake_session(snapshot("01SESSION")))

      for result <- [{:ok, 0}, {:error, :busy}] do
        assert {:noreply, quiet} = TUI.handle_info({:refresh_result, :automatic, result}, state)
        assert quiet.lines == state.lines
      end
    end

    test "a mid-turn keystroke leaves the attachments alone" do
      session = fake_session(snapshot("01SESSION"))
      busy = %{Lemieux.Conversation.new() | busy?: true}

      state = type(tui(session: session, cwd: File.cwd!(), conversation: busy), "@")
      assert state.references.refreshed_at == nil
      refute_receive {:refreshed, ^session}, 50
    end
  end

  describe "@ reference autocomplete" do
    @describetag :tmp_dir

    setup %{tmp_dir: cwd} do
      File.write!(Path.join(cwd, "mix.exs"), "")
      File.write!(Path.join(cwd, "README.md"), "")
      File.write!(Path.join(cwd, ".hidden"), "")
      File.mkdir_p!(Path.join(cwd, "lib"))
      File.write!(Path.join([cwd, "lib", "turn.ex"]), "")
      File.write!(Path.join([cwd, "lib", "session.ex"]), "")

      %{cwd: cwd}
    end

    test "/mcp add keeps its path argument without listing the directory", %{cwd: cwd} do
      state = tui(cwd: cwd) |> type("/mcp add lib/mcp.json")

      assert TUI.CompletionSources.typed_path(typed(state)) == {:argument, "lib/mcp.json"}
      assert TUI.CompletionSources.directory("lib/mcp.json") == "lib"
      assert suggestions(state) == nil
      assert state.references.directory == nil
    end

    test "a bare @ offers the working directory", %{cwd: cwd} do
      state = tui(cwd: cwd) |> type("@")

      # The environment's own order, which is what `read` lists a directory
      # in. A second ordering rule here would be a second thing to explain.
      assert suggestions(state).items == ["README.md", "lib/", "mix.exs"]
    end

    test "typing narrows by prefix", %{cwd: cwd} do
      state = tui(cwd: cwd) |> type("@RE")

      assert suggestions(state).items == ["README.md"]
    end

    test "hides dotfiles until a dot is typed", %{cwd: cwd} do
      assert suggestions(tui(cwd: cwd) |> type("@.")).items == [".hidden"]
    end

    test "completing a file leaves a space, so the next word is prose", %{cwd: cwd} do
      state = tui(cwd: cwd) |> type("@RE") |> press("tab")

      assert typed(state) == "@README.md "
      assert suggestions(state) == nil
    end

    test "Enter accepts a file reference without submitting the prompt", %{cwd: cwd} do
      state = tui(cwd: cwd) |> type("explain @RE") |> press("enter")

      assert typed(state) == "explain @README.md "
      assert state.history.entries == []
      assert suggestions(state) == nil
    end

    test "completing a directory descends into it instead of sending it", %{cwd: cwd} do
      state = tui(cwd: cwd) |> type("@li") |> press("tab")

      assert typed(state) == "@lib/"
      assert suggestions(state).items == ["session.ex", "turn.ex"]

      assert state |> press("tab") |> typed() == "@lib/session.ex "
    end

    test "keeps the prose in front of the reference", %{cwd: cwd} do
      state = tui(cwd: cwd) |> type("explain @lib/tu") |> press("tab")

      assert typed(state) == "explain @lib/turn.ex "
    end

    test "opening punctuation uses the submitted reference boundaries", %{cwd: cwd} do
      for opening <- ["(", "[", "{", "<", "'", "\"", "`"] do
        prefix = "see " <> opening
        state = tui(cwd: cwd) |> type(prefix <> "@lib/")
        assert suggestions(state).items == ["session.ex", "turn.ex"]
        completed = state |> press("tab") |> typed()
        assert completed == prefix <> "@lib/session.ex "
        assert [%Reference{path: "lib/session.ex"}] = Reference.parse(completed)
      end
    end

    test "quoted paths retain opening punctuation and escaped references stay prose", %{cwd: cwd} do
      File.write!(Path.join(cwd, "my notes.md"), "")
      state = tui(cwd: cwd) |> type(~s(see [@"my no)) |> press("tab")
      assert typed(state) == ~s(see [@"my notes.md" )

      for text <- [~S(see \@lib/), "someone@lib/", "word@lib/"] do
        assert suggestions(tui(cwd: cwd) |> type(text)) == nil
      end
    end

    test "quotes a name the prompt grammar could not read bare", %{cwd: cwd} do
      File.write!(Path.join(cwd, "last (final).md"), "")

      state = tui(cwd: cwd) |> type("@last") |> press("tab")

      assert typed(state) == "@\"last (final).md\" "
    end

    test "descends into a directory whose name has a space in it", %{cwd: cwd} do
      File.mkdir_p!(Path.join(cwd, "my notes"))
      File.write!(Path.join([cwd, "my notes", "a.md"]), "")

      state = tui(cwd: cwd) |> type("@my") |> press("tab")

      assert typed(state) == "@\"my notes/\""
      assert suggestions(state).items == ["a.md"]
      assert state |> press("tab") |> typed() == "@\"my notes/a.md\" "
    end

    # The claim the picker rests on: whatever Tab leaves on the line, the
    # session parses back as the same path. Without it the menu can offer a
    # file the prompt then declines to attach.
    test "every completion it offers is a reference the session can read back", %{cwd: cwd} do
      File.write!(Path.join(cwd, "last (final).md"), "")
      File.write!(Path.join(cwd, "a,b.ex"), "")

      items = suggestions(type(tui(cwd: cwd), "@")).items

      assert "last (final).md" in items
      assert "a,b.ex" in items

      for {item, index} <- Enum.with_index(items) do
        chosen =
          Enum.reduce(1..index//1, type(tui(cwd: cwd), "@"), fn _step, state ->
            press(state, "down")
          end)

        completed = chosen |> press("tab") |> typed()

        assert [%Reference{path: ^item}] = Reference.parse(completed),
               "completing #{inspect(item)} left #{inspect(completed)}, which does not read back"
      end
    end

    test "an email address is not a file picker", %{cwd: cwd} do
      assert suggestions(tui(cwd: cwd) |> type("mail someone@ex")) == nil
    end

    test "offers nothing before a session has said where it is working" do
      assert suggestions(tui() |> type("@")) == nil
    end

    test "a slash command still wins", %{cwd: cwd} do
      state = tui(cwd: cwd, providers: ["anthropic"]) |> type("/provider @")

      assert suggestions(state) == nil
    end

    test "a reference that is no longer the last word closes the menu", %{cwd: cwd} do
      assert suggestions(tui(cwd: cwd) |> type("@README.md and")) == nil
    end
  end
end
