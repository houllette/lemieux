defmodule Lemieux.TUI.TeamSetupTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport
  import Lemieux.TUI.TestSupport.TaskResults, only: [loaded: 1]

  alias ExRatatui.Event.{Mouse, Paste}
  alias ExRatatui.Frame
  alias Lemieux.CLI.TeamPlan
  alias Lemieux.Conversation.Command.Team
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.TUI
  alias Lemieux.TUI.{Modal, Screen, TeamSetup}
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @other "local:expert:7b"
  setup {SessionFixtures, :runtime}

  setup ctx do
    {session, provider} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir)
    owner = self()

    setup = %{
      mode: "orchestrated",
      member: "auto",
      start: fn _, spec ->
        send(owner, {:start, spec})
        {:error, :test_failure}
      end
    }

    state =
      tui(
        session: session,
        id: Session.id(session),
        clock: fn -> 0 end,
        commands: [Team],
        cwd: ctx.tmp_dir,
        models: ["test:model"],
        discovered_models: [@other]
      )

    %{state: put_in(state.resume[:team_setup], setup), provider: provider}
  end

  test "setup separates the prompt, error, hint and next action and marks reviewed values", ctx do
    state = TeamSetup.open(ctx.state, "swarm", "")
    cells = painted_cells(press(state, "enter"))
    assert label_cell(cells, "What should the team").fg == :yellow
    assert label_cell(cells, "Describe the outcome").fg == :gray
    assert label_cell(cells, "Enter a goal").fg == :light_red
    assert label_cell(cells, "[Next]").fg == :green
    assert label_cell(cells, "[Cancel]").fg != :green

    review =
      Enum.reduce(1..6, type(state, "Investigate"), fn _, state -> press(state, "enter") end)

    cells = painted_cells(review)
    assert label_cell(cells, "Goal ·").fg == :yellow
    assert label_cell(cells, "Investigate").fg == :green
    assert label_cell(cells, "Lead proposes checks").fg == :gray
    assert label_cell(cells, "› [Draft plan]").fg == :cyan
  end

  test "model pages clamp to the visible list and never wrap back to the same row", ctx do
    start = TeamSetup.open(ctx.state, "orchestrated", "Test paging")
    lead = Enum.reduce(1..4, start, fn _, state -> press(state, "enter") end)
    first = press(lead, "page_up")
    assert first.modal.selected == 0
    last = press(first, "page_down")
    assert last.modal.selected == 1
    assert press(last, "page_down").modal.selected == 1
  end

  test "the compact catalog pages by the displayed rows and keeps a no-match search inert", ctx do
    models =
      for i <- 1..20 do
        id = "test:route#{i}"
        %{label: id, value: id, search: id}
      end

    state = ctx.state
    state = put_in(state.catalog.team_model_choices, models)
    start = TeamSetup.open(state, "orchestrated", "Test paging")
    lead = Enum.reduce(1..4, start, fn _, state -> press(state, "enter") end)
    compact = put_in(lead.terminal, %{lead.terminal | width: 38, height: 12}) |> press("page_up")
    frame = %Frame{width: 38, height: 12}
    count = Regex.scan(~r/test:route\d+/, screen_at(compact, frame)) |> length()
    assert count > 0
    assert press(compact, "page_down").modal.selected == count
    empty = compact |> type("nomatch") |> press("down") |> press("enter")
    assert screen_at(empty, frame) =~ "No matching models"
    assert TUI.Wizard.current(empty.modal).id == :lead
    refute_received {:start, _}
  end

  test "resume restores the partial brief and opens at the first unanswered question", ctx do
    brief = %{"goal" => "Invoice search", "success" => "", "constraints" => "Offline"}

    entries = [
      Lemieux.Entry.new(:extension_state, %{
        "namespace" => "lemieux.workflow",
        "value" => %{"phase" => "planning", "after_revision" => 1}
      }),
      Lemieux.Entry.new(:extension_state, %{
        "namespace" => "lemieux.plan",
        "revision" => 2,
        "value" => %{"brief" => brief, "tasks" => []}
      })
    ]

    state = TUI.PlanPanel.restore(ctx.state, entries)
    assert screen(press(state, "f5")) =~ "Invoice search"
    wizard = TeamSetup.open(state, "orchestrated", "")
    assert TUI.QuestionFlow.current(wizard.modal).id == :success
    assert wizard.modal.answers.goal == %{"text" => "Invoice search"}
    assert ExRatatui.textarea_get_value(wizard.modal.inputs.constraints) == "Offline"
    assert TeamSetup.open(state, "swarm", "New goal").modal.index == 0
    fresh = state |> TUI.PlanPanel.restore([]) |> TeamSetup.open("swarm", "")
    assert ExRatatui.textarea_get_value(fresh.modal.inputs.goal) == ""
    refute fresh.session_view.planning
    assert Scripted.requests(ctx.provider) == []
  end

  test "F6 copies the full paste into the goal and cancellation preserves the compact draft",
       ctx do
    goal = String.duplicate("Trace the cold path. ", 60) <> "Include timings."
    assert {:noreply, pasted} = TUI.handle_event(%Paste{content: goal}, ctx.state)
    label = typed(pasted)
    assert label =~ "Characters]"

    wizard = pasted |> press("f6") |> loaded() |> press("g")
    assert ExRatatui.textarea_get_value(wizard.modal.inputs.goal) == goal
    cancelled = press(wizard, "esc")
    assert typed(cancelled) == label
    assert TUI.Pastes.text(cancelled) == goal
    assert Scripted.requests(ctx.provider) == []
  end

  test "F6 offers guided startup, copies a draft into its own editor and restores the cursor",
       ctx do
    state = ctx.state |> type("keep this") |> press("left")
    panel = state |> press("f6") |> loaded()
    frame = screen_at(panel, %Frame{width: 64, height: 20})
    assert frame =~ "[g Start team]"
    assert frame =~ "[u Start swarm]"
    refute frame =~ "New teammates"
    assert press(panel, "m").modal.form == nil
    assert press(panel, "n").modal.form == nil

    state = panel |> click("[u Start swarm]") |> type(" separate")
    assert state.modal.kind == :team_setup
    assert screen(state) =~ "keep this separate"
    assert screen_at(state, %Frame{width: 38, height: 12}) =~ "Swarm"
    state = state |> press("esc") |> type("!")
    assert typed(state) == "keep thi!s"
    assert press(panel, "g").modal.kind == :team_setup
    assert Scripted.requests(ctx.provider) == []
  end

  test "collects a real goal and definition of done and lets the user edit before review", ctx do
    state = ctx.state |> TeamSetup.open("swarm", "") |> press("enter")
    assert screen(state) =~ "Enter a goal"
    state = state |> type("Investigate") |> press("enter", ["shift"]) |> type("time-outs")
    state = press(state, "tab")
    assert screen(state) =~ "Leave blank"
    state = state |> type("Regression test") |> press("enter")
    assert screen(state) =~ "optional"
    state = state |> press("back_tab") |> type(" passes") |> press("enter") |> press("enter")
    assert screen(state) =~ "› Swarm"
    state = state |> press("up") |> press("enter")
    assert screen(state) =~ "› test:model"

    state = state |> type("unknown") |> press("enter")
    assert screen(state) =~ "No matching models"
    state = Enum.reduce(1..7, state, fn _, state -> press(state, "backspace") end)
    assert {:noreply, state} = TUI.handle_event(%Paste{content: @other}, state)
    state = press(state, "enter")
    assert screen(state) =~ "› auto"
    state = state |> press("down") |> press("enter")
    assert screen(state) =~ "Regression test passes"
    assert screen(state) =~ "read-only plan"
    assert screen(state) =~ "new session"
    assert screen(state) =~ "Draft plan"
    assert screen(state) =~ "Orchestrated"
    assert screen(state) =~ @other
    assert Scripted.requests(ctx.provider) == []
    refute_received {:start, _}

    state = press(state, "enter")
    assert state.resume.busy?

    assert {:noreply, resized} =
             TUI.handle_event(%ExRatatui.Event.Resize{width: 25, height: 10}, state)

    assert resized.modal.launching == state.modal.launching
    assert resized.terminal.width == 25
    assert resized.terminal.height == 10
    assert press(resized, "enter").modal.launching == state.modal.launching

    assert_receive {:start,
                    %{
                      goal: "Investigate\ntime-outs",
                      success: "Regression test passes",
                      constraints: "",
                      mode: "orchestrated",
                      lead: @other,
                      member: "lead"
                    }}

    assert_receive {:team_launch, _, {:error, :test_failure}} = error
    assert {:noreply, retry} = TUI.handle_info(error, state)
    refute retry.resume.busy?
    assert screen(retry) =~ "Could not start"
    assert screen(retry) =~ "Regression test passes"
  end

  test "mouse navigation, explicit catalog choices and edits in the review", ctx do
    state = ctx.state |> TeamSetup.open("orchestrated", "fix CI") |> click("[Next]")
    state = state |> type("CI passes") |> click("[Next]") |> type("offline") |> click("[Next]")
    state = state |> click("Swarm") |> click("[Next]") |> click("[Next]")
    state = state |> click(@other) |> click("[Review]")
    assert screen(state) =~ @other
    state = state |> click("Goal") |> type(" today")
    assert screen(state) =~ "fix CI today"
    assert click(state, "[Cancel]").modal == nil
    assert Scripted.requests(ctx.provider) == []
    refute_received {:start, _}
  end

  test "a narrow review names the handoff and only an explicit action requests a plan", ctx do
    frame = %Frame{width: 38, height: 12}
    state = ctx.state
    state = put_in(state.resume.team_setup.member, "lead")
    state = put_in(state.terminal, %{state.terminal | width: 38, height: 12})
    state = TeamSetup.open(state, "swarm", "find the bug")
    state = Enum.reduce(1..4, state, fn _, state -> press(state, "enter") end)
    assert screen_at(state, frame) =~ "› test:model"
    state = press(state, "enter")
    assert screen_at(state, frame) =~ "› lead"
    review = press(state, "enter")
    cells = screen_at(review, frame)
    assert cells =~ "Goal · find the bug"
    assert cells =~ "Done · Lead proposes checks"
    assert cells =~ "Mode · Swarm"
    assert cells =~ "Members · lead"
    assert cells =~ "read-only plan"
    assert cells =~ "prior chat saved"
    assert cells =~ "Review before members start"
    assert cells =~ "[Draft plan]"

    tiny = put_in(review.terminal.width, 24)
    assert screen_at(tiny, %{frame | width: 24}) =~ "Enlarge window"
    refute press(tiny, "enter").resume.busy?
    assert {:noreply, ^review} = TUI.handle_event(%{key("enter") | kind: "repeat"}, review)
    assert review |> press("down") |> press("enter") |> screen() =~ "find the bug"
    refute_received {:start, _}

    pending = click(review, "[Draft plan]")
    assert pending.resume.busy?

    assert_receive {:start,
                    %{
                      goal: "find the bug",
                      success: "",
                      constraints: "",
                      member: "lead",
                      mode: "swarm"
                    }}

    assert_receive {:team_launch, _, {:error, :test_failure}}
    assert Scripted.requests(ctx.provider) == []
  end

  test "effort follows the highlighted route, respects policy and stays independent on the lead model",
       ctx do
    levels = fn
      "test:model" -> ~w(default low high)
      _ -> []
    end

    state = ctx.state
    state = put_in(state.resume.team_setup[:efforts], levels)
    state = TeamSetup.open(state, "orchestrated", "Check search")
    lead = Enum.reduce(1..4, state, fn _, state -> press(state, "enter") end)
    assert screen(lead) =~ "Effort · default"
    high = click(lead, "[←]")
    assert screen_at(high, %Frame{width: 38, height: 12}) =~ "Effort · high"
    cells = widget_cells(Modal.render(high, Screen.panes(high)))
    assert label_cell(cells, "Effort ·").fg == :yellow
    assert label_cell(cells, "high").fg == :green
    assert label_cell(cells, "› test:model").fg == :cyan
    assert :underlined in label_cell(cells, "Lead │ Members").modifiers
    other = press(high, "down")
    refute screen(other) =~ "[←]"
    assert screen(press(other, "up")) =~ "Effort · default"
    assert screen(type(high, "no-such-model")) =~ "No matching models"
    refute screen(type(high, "missing")) =~ "[→]"

    auto = press(high, "enter")
    assert screen(auto) =~ "role defaults"
    refute screen(auto) =~ "[→]"
    review = auto |> press("down") |> click("[→]") |> press("enter")
    assert screen(review) =~ "test:model · high"
    assert screen(review) =~ "Members · lead · low"
    assert screen(press(review, "back_tab")) =~ "Effort · low"

    policy = fn
      {:set_reasoning_effort, "low"} -> {:deny, "disabled"}
      _ -> :allow
    end

    denied = put_in(review.tool_choices.command_policy, policy)
    refute press(denied, "enter").resume.busy?
    member = press(denied, "back_tab")
    assert screen(press(member, "right")) =~ "Effort · high"
    stale = put_in(review.resume.team_setup.efforts, fn _ -> [] end)
    refute press(stale, "enter").resume.busy?
    refute_received {:start, _}
    assert Scripted.requests(ctx.provider) == []
  end

  test "an oversized Unicode brief stays editable without being silently shortened", ctx do
    state = TeamSetup.open(ctx.state, "orchestrated", "")
    full = String.duplicate("é", div(TeamPlan.limit(:goal), 2))
    assert {:noreply, state} = TUI.handle_event(%Paste{content: full <> "!"}, state)
    state = press(state, "enter")
    assert screen(state) =~ "Use at most #{TeamPlan.limit(:goal)} bytes."
    assert screen(state) =~ full <> "!"
    state = state |> press("backspace") |> press("enter")
    assert screen(state) =~ "What will prove"
    assert state.modal.answers.goal["text"] == full
  end

  test "a policy, session or catalog change before review cannot submit a different plan", ctx do
    ready = ctx.state |> TeamSetup.open("swarm", "goal") |> press("enter") |> type("done")
    ready = Enum.reduce(1..5, ready, fn _, state -> press(state, "enter") end)
    assert screen(ready) =~ "Draft plan"

    for stale <- [
          put_in(ready.resume.busy?, true),
          put_in(ready.resume.down, :lost),
          put_in(ready.conversation.busy?, true),
          put_in(ready.resume[:team_setup], nil),
          put_in(ready.tool_choices.statuses, [%{name: "team", enabled?: false}]),
          put_in(ready.catalog.team_model_choices, []),
          %{ready | session: self()}
        ] do
      assert press(stale, "enter").modal.kind == :team_setup
    end

    for denied <- [
          :new,
          {:plan, ""},
          {:plan, "approve"},
          {:team, :status, nil},
          {:team, :mode, "swarm"},
          {:team, :model, "auto"},
          {:set_model, "test:model"}
        ] do
      policy = fn action -> if action == denied, do: {:deny, "locked"}, else: :allow end
      blocked = put_in(ready.tool_choices.command_policy, policy)
      assert press(blocked, "enter").modal.kind == :team_setup
    end

    refute_received {:start, _}
    assert Scripted.requests(ctx.provider) == []
  end

  test "only an idle, eligible solo session offers setup and the allowed modes", ctx do
    state = ctx.state

    for blocked <- [
          put_in(state.resume.busy?, true),
          put_in(state.resume.down, :lost),
          put_in(state.conversation.busy?, true),
          put_in(state.history[:dispatch], %{}),
          put_in(state.references[:skill_load], %{}),
          put_in(state.elixir_mode?, true),
          put_in(state.turn.compacting, %{}),
          put_in(state.tools.question_flow, %{}),
          put_in(state.tools.mcp_flow, %{}),
          put_in(state.resume[:team_setup], nil),
          put_in(state.tool_choices.statuses, [%{name: "team", enabled?: false}]),
          put_in(state.tool_choices.statuses, [%{name: "team", enabled?: true}]),
          put_in(state.conversation.commands, [])
        ] do
      refute TeamSetup.available?(blocked, "orchestrated")
      refute TeamSetup.available?(blocked, "swarm")
    end

    policy = fn
      {:team, :mode, "swarm"} -> {:deny, "disabled"}
      {:set_provider, "local"} -> {:deny, "locked"}
      _ -> :allow
    end

    state = put_in(state.tool_choices.command_policy, policy)
    refute TeamSetup.available?(state, "swarm")
    assert TeamSetup.available?(state, "orchestrated")
    panel = state |> press("f6") |> loaded()
    refute screen(panel) =~ "Start swarm"
    assert press(panel, "u").modal.kind == :tasks
    state = panel |> press("g") |> type("goal") |> press("enter") |> type("done")
    state = state |> press("enter") |> press("enter")
    refute screen(state) =~ "Swarm"
    refute screen(press(state, "enter")) =~ @other
  end

  defp click(state, label) do
    {_, rect} =
      Enum.find(Modal.render(state, Screen.panes(state)), fn
        {%ExRatatui.Widgets.Paragraph{text: text}, _} -> rendered_text(text) =~ label
        _ -> false
      end)

    assert {:noreply, state} =
             TUI.handle_event(%Mouse{kind: "down", button: "left", x: rect.x, y: rect.y}, state)

    state
  end
end
