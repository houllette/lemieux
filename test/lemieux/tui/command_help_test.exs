defmodule Lemieux.TUI.CommandHelpTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport
  alias ExRatatui.Event.{Mouse, Paste, Resize}
  alias ExRatatui.Frame
  alias Lemieux.Conversation.Command
  alias Lemieux.Extensions.Workspace.Skill
  alias Lemieux.TUI

  defmodule CustomHelp do
    @behaviour Command
    @impl true
    def spec, do: %{name: "help", description: "host guide", action: :custom_help}
    @impl true
    def parse(_, _), do: [{:say, "local guide"}]
    @impl true
    def perform(acc, _, _), do: acc
  end

  test "help starts on visible commands, supports filtering and fills without executing" do
    state = tui(lines: [{:model, "Keep this answer"}], scroll: 2)
    shown = command(state, "/help")
    assert shown.lines == state.lines
    assert shown.modal.kind == :inspector

    for {w, h} <- [{48, 16}, {80, 24}, {110, 34}] do
      {:noreply, resized} = TUI.handle_event(%Resize{width: w, height: h}, shown)
      cells = painted_cells(resized, %Frame{width: w, height: h})
      text = Enum.map_join(cells, & &1.symbol)
      assert text =~ "/model"
      assert text =~ "/provider"
      assert text =~ "Keys"
    end

    offered = type(shown, "rewind")
    assert screen(offered) =~ "/rewind N"
    refute screen(offered) =~ "/approve"
    filled = press(offered, "enter")
    assert typed(filled) == "/rewind"
    assert filled.modal == nil
    assert filled.lines == state.lines
    assert filled.scroll == shown.scroll
  end

  test "a topic starts on the requested command with its example and limits, and supports aliases" do
    shown = command(tui(), "/help review")
    assert screen(shown) =~ "/review staged"
    assert screen(shown) =~ "48,000"
    assert screen(shown) =~ "Untracked"
    assert screen(shown) =~ "Esc"
    assert press(shown, "esc").lines == []
    assert screen(command(tui(), "/help colour")) =~ "/color"
    missing = command(tui(), "/help hidden-here")
    assert screen(missing) =~ "No matches"
    assert press(missing, "enter").modal != nil
    assert screen(press(missing, "u", ["ctrl"])) =~ "/model"
  end

  test "the host owns the command name, capability checks and skill collisions" do
    assert screen(command(tui(commands: [CustomHelp]), "/help")) =~ "local guide"

    deny = fn
      :help -> {:deny, "Guide disabled"}
      _ -> :allow
    end

    denied = command(tui(command_policy: deny), "/help tools")
    assert denied.modal == nil
    assert screen(denied) =~ "Guide disabled"

    skill = %Skill{
      name: "model",
      description: "other",
      path: "/tmp/model",
      root: ".",
      source: :project
    }

    policy = fn
      :model_status -> {:deny, "Model locked"}
      _ -> :allow
    end

    state = tui(command_policy: policy, skills: [skill], models: ["test:model"])
    refute Enum.any?(TUI.Composer.command_definitions(state), &(&1.name == "model"))
    assert suggestions(type(state, "/model ")) == nil
    typed = press(state, "enter")
    assert screen(typed) =~ "Model locked"
    assert typed.references.skill_load == nil
  end

  test "source labels, paste, key list and documentation survive navigation" do
    skill = %Skill{
      name: "translate",
      description: "Translate résumé",
      path: "SKILL.md",
      root: ".",
      source: {:repository, "."}
    }

    shown = command(tui(skills: [skill]), "/help")
    skills = press(shown, "tab")
    assert {:noreply, filtered} = TUI.handle_event(%Paste{content: "résumé"}, skills)
    assert screen(filtered) =~ "/translate"
    assert screen(filtered) =~ "Project"
    keys = press(filtered, "tab")
    assert screen(keys) =~ "ctrl-c"
    links = press(keys, "tab")
    assert screen(links) =~ "https://hexdocs.pm/lemieux"
    assert press(links, "back_tab").modal.tab == "Keys"
  end

  test "search reaches long-form subcommands and excludes verbs declined by the host" do
    state = tui(commands: [Command.AgentMemory])
    shown = command(state, "/help reindex")
    assert [%{label: "/agent-memory"}] = shown.modal.rows
    assert screen(press(shown, "end")) =~ "replace SCOPE KEY ENTRY_ID TEXT"

    deny = fn
      {:mcp_remove, _} -> {:deny, "No changes"}
      _ -> :allow
    end

    help = command(tui(command_policy: deny), "/help mcp")
    assert screen(help) =~ "add PATH"
    refute screen(help) =~ "remove NAME"
    refute screen(type(tui(command_policy: deny), "/mcp")) =~ "remove NAME"
  end

  test "wheel, page keys and the mouse operate only the visible viewer" do
    shown = tui() |> sized() |> command("/help")
    moved = press(shown, "page_down")
    assert moved.modal.index > 1
    assert moved.scroll == shown.scroll
    assert {:noreply, back} = TUI.handle_event(%Mouse{kind: "scroll_up"}, moved)
    assert back.modal.index < moved.modal.index

    frame = %Frame{width: 80, height: 24}
    point = label_cell(painted_cells(shown, frame), "/provider")

    assert {:noreply, picked} =
             TUI.handle_event(
               %Mouse{kind: "down", button: "left", x: point.col, y: point.row},
               shown
             )

    assert picked.modal.index != shown.modal.index
    assert screen(picked) =~ "Switch connections"
    assert press(picked, "esc").modal == nil
  end
end
