defmodule Lemieux.TUI.CommandPaletteTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.{Mouse, Resize}
  alias ExRatatui.Frame
  alias Lemieux.Conversation.Command
  alias Lemieux.Conversation.Command.Builtin
  alias Lemieux.TUI
  alias Lemieux.TUI.Composer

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
      if spec.accepts_arguments?, do: assert(is_binary(spec.guide[:syntax]), spec.name)
    end
  end

  test "a short, stable quick list makes the complete permitted catalog one key away" do
    state = type(tui(commands: [Command.Team]), "/")

    assert Enum.map(suggestions(state).items, &(String.split(&1) |> hd())) ==
             ~w(/model /resume /plan /team /diff /tools /context /help)

    assert paint(resize(state, 48, 16)) =~ "All commands"
    assert paint(resize(state, 48, 16)) =~ "Enter"
    all = press(state, "back_tab")
    assert all.command_tab == "All commands"
    expected = Enum.map(Composer.command_definitions(all), &("/" <> &1.name))
    {seen, _} = Enum.map_reduce(expected, all, fn _, s -> {select_name(s), press(s, "down")} end)
    assert Enum.sort(seen) == Enum.sort(expected)
    assert length(Enum.uniq(seen)) == length(expected)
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
