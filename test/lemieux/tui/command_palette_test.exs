defmodule Lemieux.TUI.CommandPaletteTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.{Mouse, Resize}
  alias ExRatatui.Frame
  alias Lemieux.CLI.SessionIndex
  alias Lemieux.Conversation.Command
  alias Lemieux.Conversation.Command.Builtin
  alias Lemieux.TUI
  alias Lemieux.TUI.{Composer, Width}

  defmodule HostModel do
    @behaviour Command
    @impl true
    def spec,
      do: %{name: "model", aliases: ["route"], description: "host models", action: :host_models}

    @impl true
    def parse(_, _), do: [{:say, "local catalog"}]
    @impl true
    def perform(acc, _, _), do: acc
  end

  defp resize(state, width, height) do
    assert {:noreply, next} = TUI.handle_event(%Resize{width: width, height: height}, state)
    next
  end

  defp paint(state) do
    frame = %Frame{width: state.terminal.width, height: state.terminal.height}
    Enum.map_join(painted_cells(state, frame), & &1.symbol)
  end

  defp select_name(state) do
    list = suggestions(state)
    list.items |> Enum.at(list.selected) |> String.split() |> hd()
  end

  test "every shipped visible command has an argument contract and useful guidance" do
    for module <-
          Builtin.all() ++
            Builtin.elixir() ++ [Command.A2A, Command.Browser, Command.AgentMemory, Command.Team],
        spec = Command.spec!(module),
        not spec.hidden? do
      assert %{group: group, intent: intent, note: note} = spec[:guide], spec.name
      assert intent in [:inspect, :choose, :input, :review, :act]
      assert group != "" and String.length(note) > 12
      assert is_binary(spec.guide[:label]), spec.name
      assert Width.of(spec.guide.label) in 4..27, spec.name
      if spec.accepts_arguments?, do: assert(is_binary(spec.guide[:syntax]), spec.name)
    end
  end

  test "a short, stable quick list makes the complete permitted catalog one key away" do
    state = type(tui(commands: [Command.Team]), "/")

    assert Enum.map(suggestions(state).items, &(String.split(&1) |> hd())) ==
             ~w(/model /resume /plan /team /diff /tools /context /help)

    quick = paint(resize(state, 48, 16))
    assert quick =~ "All commands"
    assert quick =~ "Shift-Tab all · test:model"
    assert quick =~ "Enter"
    refute quick =~ "test:model · "
    all = press(state, "back_tab")
    assert all.command_tab == "All commands"
    expected = Enum.map(Composer.command_definitions(all), &("/" <> &1.name))
    {seen, _} = Enum.map_reduce(expected, all, fn _, s -> {select_name(s), press(s, "down")} end)
    assert Enum.sort(seen) == Enum.sort(expected)
    assert length(Enum.uniq(seen)) == length(expected)
  end

  test "narrow help keeps the key to other sections and drops incomplete hints" do
    help = tui() |> command("/help") |> resize(48, 16) |> paint()
    assert help =~ "[Enter Details]  Esc close · Tab sections"
    refute help =~ "→ de…"
  end

  test "a custom command owns its aliases, argument behavior and help, even over a quick name" do
    state = tui(commands: [HostModel], models: ["test:one"])
    assert select_name(type(state, "/route")) == "/model"
    assert screen(state) =~ "host models"
    assert typed(press(state, "tab")) == "/model"
    assert screen(press(state, "enter")) =~ "local catalog"

    assert tui(commands: [HostModel], models: ["test:one"]) |> type("/model ") |> suggestions() ==
             nil
  end

  test "the tier picker advertises its shortcut once, and typed search preserves the toggle" do
    all = tui(fast_modes: ["fast"]) |> sized() |> type("/") |> press("back_tab")
    assert select_name(all) == "/model"
    assert paint(all) =~ "Related"
    assert paint(all) =~ "/provider"
    refute Enum.any?(suggestions(all).items, &String.starts_with?(&1, "/fast "))
    priority = all |> press("down") |> press("down")
    assert select_name(priority) == "/priority"
    assert paint(priority) =~ "Shortcut /fast"
    assert select_name(type(priority, "fa")) == "/fast"

    policy = fn
      :priority_status -> {:deny, "No picker"}
      _ -> :allow
    end

    standalone =
      tui(fast_modes: ["fast"], command_policy: policy) |> type("/") |> press("back_tab")

    assert Enum.any?(suggestions(standalone).items, &String.starts_with?(&1, "/fast "))
    refute paint(type(tui(), "/priority")) =~ "/fast"
  end

  test "the visible list owns page keys, wheel and clicks without running the choice" do
    state =
      tui(lines: for(i <- 1..80, do: {:model, "line #{i}"}))
      |> resize(80, 24)
      |> type("/")
      |> press("back_tab")

    first_count = length(suggestions(state).items)
    moved = press(state, "page_down")
    assert moved.command_index == first_count
    assert moved.scroll == state.scroll
    assert press(moved, "page_up").command_index == 0
    rect = suggestion_rect(state)
    click = %Mouse{kind: "down", button: "left", x: rect.x + 3, y: rect.y + 3}
    assert {:noreply, clicked} = TUI.handle_event(click, state)
    assert clicked.command_index == 2
    assert typed(clicked) == "/"
    assert clicked.lines == state.lines
    assert {:noreply, rolled} = TUI.handle_event(%{click | kind: "scroll_down"}, clicked)
    assert rolled.command_index > 2
    assert rolled.scroll == state.scroll
    assert typed(press(rolled, "tab")) |> String.starts_with?(select_name(rolled))
  end

  test "exact actions keep their shortcut, partial names with consequences fill first" do
    for name <- ~w(plan retry update quit new compact init approve deny usage) do
      state = tui() |> type("/" <> String.slice(name, 0..-2//1))
      assert select_name(state) == "/" <> name
      filled = press(state, "enter")
      assert typed(filled) == "/" <> name
      assert filled.history.entries == []
      assert filled.lines == []
    end

    assert typed(command(tui(), "/shell")) == "/shell "
    assert screen(command(tui(), "/shell")) =~ "git status"
  end

  test "an empty field wraps its explanation and example within a narrow frame" do
    field = tui() |> type("/memory --project ") |> resize(48, 16)
    text = paint(field)
    assert text =~ "Project instruction"
    assert text =~ "Try  /memory --project"
    assert text =~ "first"
    assert typed(field) == "/memory --project "
    assert press(field, "esc").lines == []
  end

  test "a menu clipped by resize cannot run an invisible completion or change the selected model" do
    session = fake_session(snapshot("01SESSION"))

    state =
      tui(session: session, models: ["test:one", "test:two"])
      |> sized()
      |> type("/model ")
      |> press("down")

    tiny = resize(state, 34, 5)
    assert TUI.Composer.autocomplete(tiny, TUI.Screen.panes(tiny)) == []
    assert typed(press(tiny, "enter")) == "/model "
    assert typed(press(tiny, "tab")) == "/model "
    refute_received {:set_model, _}
    assert typed(press(resize(tiny, 48, 16), "enter")) == "/effort "
    assert_receive {:set_model, "test:two"}

    draft = tui() |> resize(12, 5) |> type("/he")
    refute press(draft, "enter").modal
    assert typed(draft) == "/he"
  end

  test "a denied exact argument cannot accept a similarly named route or level" do
    policy = fn
      {:set_model, "test:fast"} -> {:deny, "Locked model"}
      {:set_provider, "code"} -> {:deny, "Locked provider"}
      {:set_reasoning_effort, "high"} -> {:deny, "Locked effort"}
      _ -> :allow
    end

    for {line, word} <- [
          {"/provider code", "provider"},
          {"/model fast", "model"},
          {"/effort high", "effort"}
        ] do
      state =
        tui(
          session: fake_session(snapshot("01SESSION")),
          providers: ["code", "codex"],
          models: ["test:fast", "test:faster"],
          efforts: ["xhigh", "high"],
          command_policy: policy
        )

      typed = type(state, line)
      assert is_nil(suggestions(typed))
      assert screen(press(typed, "enter")) =~ "Locked " <> word
    end

    refute_received {:set_model, _}
    refute_received {:set_provider, _}
    refute_received {:set_reasoning_effort, _}
  end

  test "duplicate resume names and matching preview text cannot replace a literal ID" do
    sessions = [
      %SessionIndex{id: "01ABC", shorthand: "daily", preview: "mentions 02DEF"},
      %SessionIndex{id: "02DEF", shorthand: "daily", preview: "second"}
    ]

    draft = tui(sessions: sessions) |> type("/resume daily") |> press("down")
    assert paint(draft) =~ "02DEF"
    assert typed(press(draft, "tab")) == "/resume 02DEF"
    owner = self()

    resume = fn id, _ ->
      send(owner, {:resume, id})
      {:error, :already_open}
    end

    explicit = tui(sessions: sessions, resume_session: resume) |> type("/resume 02DEF")
    refute suggestions(explicit)
    press(explicit, "enter")
    assert_receive {:resume, "02DEF"}
    assert_receive {:resume_result, "02DEF", {:error, :already_open}}
  end

  test "literal session names and effort levels outrank matches in longer strings" do
    sessions = [
      %SessionIndex{id: "01ABC", shorthand: "work", preview: "mentions daily"},
      %SessionIndex{id: "02DEF", shorthand: "daily", preview: "second"}
    ]

    assert typed(tui(sessions: sessions) |> type("/resume daily") |> press("tab")) ==
             "/resume daily"

    assert typed(tui(efforts: ["xhigh", "high"]) |> type("/effort high") |> press("tab")) ==
             "/effort high"
  end

  test "a value picker names the action and its actual binding" do
    state =
      tui(models: ["test:one", "test:two"], keys: %{"f2" => "submit", "enter" => "newline"})
      |> resize(48, 16)
      |> type("/model ")

    assert paint(state) =~ "Model · f2 select"
    assert paint(state) =~ "Tab fill"
    assert paint(resize(state, 20, 10)) =~ "Model"
  end

  test "a partial memory search cannot start a rebuild" do
    state = tui(commands: [Command.AgentMemory]) |> type("/agent-memory rein")
    filled = press(state, "enter")
    assert typed(filled) == "/agent-memory reindex"
    assert filled.lines == []
    assert filled.history.entries == []
  end

  test "palette detail uses real state, binding labels, and keeps the active choice readable on resize" do
    state =
      tui(models: ["test:model", "test:second"], keys: %{"f2" => "submit", "enter" => "newline"})
      |> type("/")
      |> resize(112, 30)

    assert paint(state) =~ "test:model"
    assert paint(state) =~ "f2"
    assert paint(state) =~ "2 models"
    next = state |> press("down") |> press("down") |> resize(48, 16)
    assert paint(next) =~ "› /plan"
    assert paint(next) =~ "model"
    assert typed(press(next, "tab")) == "/plan"
  end
end
