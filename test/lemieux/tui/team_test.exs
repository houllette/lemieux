defmodule Lemieux.TUI.TeamTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport
  import Lemieux.TUI.TestSupport.TaskResults, only: [loaded: 1, updated: 1]

  alias ExRatatui.Frame
  alias Lemieux.Agent.Team
  alias Lemieux.CLI.ConfigReload
  alias Lemieux.CLI.Tasks
  alias Lemieux.Conversation.Command.Team, as: Command
  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.TUI
  alias Lemieux.TUI.TaskPanel
  alias Lemieux.TUI.Updates
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  setup ctx do
    {parent, lead} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir)
    state = tui(session: parent, id: Session.id(parent), cwd: ctx.tmp_dir, commands: [Command])
    %{parent: parent, lead: lead, state: state}
  end

  defp launch(parent, script) do
    provider = Scripted.new(script)
    args = %{"action" => "spawn", "name" => "qa", "task" => "Inspect the traces"}

    assert {:ok, %{"session_id" => id}} =
             Team.command(parent, args, providers: %{"researcher" => provider})

    id
  end

  defp settle_team(parent) do
    assert {:ok, _} = Team.command(parent, %{"action" => "wait", "until" => "idle"})
  end

  test "member details keep the full queued and active brief beyond the output tail",
       %{state: state, parent: parent} do
    calls =
      for n <- 1..10 do
        Scripted.tool_call("step#{n}", "team", %{
          "action" => "message",
          "to" => "lead",
          "text" => "Verified row #{n}"
        })
      end

    id = launch(parent, [Scripted.complete("first")] ++ calls ++ [Scripted.complete("checked")])
    settle_team(parent)
    assert :ok = Team.pause(parent)
    task = String.duplicate("Check the public interface. ", 15) <> "Report the final mismatch."

    assert {:ok, _} =
             Team.command(parent, %{"action" => "assign", "name" => "qa", "task" => task})

    queued = state |> press("f6") |> loaded() |> press("v")
    assert TaskPanel.cache(queued).detail.instructions =~ task
    assert :ok = Team.resume(parent)
    settle_team(parent)

    assert {:ok, %{"members" => [%{"status" => "idle", "result" => "checked"}]}} =
             Team.roster(parent)

    inspected = state |> press("f6") |> loaded() |> press("v")
    detail = TaskPanel.cache(inspected).detail
    assert detail.instructions =~ id
    assert detail.instructions =~ task
    assert detail.logs =~ "checked"
    refute detail.logs =~ "Report the final mismatch."
    assert :ok = Team.stop(parent)
  end

  test "inspection is asynchronous, scoped to this sitting and stays available during a turn",
       %{state: state, parent: parent, lead: lead} do
    state = put_in(state.conversation.busy?, true) |> command("/team")
    assert_receive {:team_result, {^parent, message}} = answer
    assert message =~ "No team"
    assert {:noreply, state} = TUI.handle_info(answer, state)
    assert lmx_text(state) =~ "/team members"
    assert {:noreply, stale} = TUI.handle_info({:team_result, {self(), "old chat"}}, state)
    refute lmx_text(stale) =~ "old chat"
    assert Scripted.requests(lead) == []
  end

  test "restart can leave a settled reader but rechecks work queued since the last refresh",
       ctx do
    launch(ctx.parent, [Scripted.complete("read"), Scripted.complete("rechecked")])
    settle_team(ctx.parent)
    owner = self()

    host = %{
      config_status: &ConfigReload.restart_status/1,
      restart: fn receipt ->
        send(owner, {:prepared, receipt})
        :ok
      end
    }

    state = ctx.state |> press("f6") |> loaded() |> press("esc")
    state = put_in(state.status.update.host, host)
    state = put_in(state.status.update.phase, :restart)
    assert [%{agent_type: :team, active?: true, status: "idle"}] = TaskPanel.cache(state).rows
    assert :ok = Team.pause(ctx.parent)

    assert {:ok, _} =
             Team.command(ctx.parent, %{
               "action" => "assign",
               "name" => "qa",
               "task" => "Check again"
             })

    assert {:error, :busy} = ConfigReload.restart_status(ctx.parent)
    assert Updates.request(state).status.update.phase == :restart
    refute_received {:prepared, _}

    assert :ok = Team.resume(ctx.parent)
    settle_team(ctx.parent)
    assert :current = ConfigReload.restart_status(ctx.parent)
    assert Updates.request(state).status.update.phase == :restarting
    id = state.id
    assert_received {:prepared, %{id: ^id}}
    assert_received :restart_update
    assert :ok = Team.stop(ctx.parent)
  end

  test "an idle retained member is reachable without a spinner or background polling",
       %{state: state, parent: parent, lead: lead} do
    id = launch(parent, [Scripted.complete("traces clear"), Scripted.complete("followed up")])
    settle_team(parent)

    state = state |> type("keep draft") |> press("f6") |> loaded()

    assert %{agent_type: :team, agent_id: ^id, active?: true, running?: false} =
             row =
             TaskPanel.selected(state)

    assert row.role =~ "researcher"
    assert row.statistics =~ "1 request"
    assert TaskPanel.cache(state).detail.logs =~ "Assignment\nInspect the traces"
    assert TaskPanel.cache(state).detail.logs =~ "traces clear"
    assert [%{content: title}] = TaskPanel.title(state, 80)
    refute title =~ "Tasks 1"

    surface = screen_at(state, %Frame{width: 112, height: 40})
    assert surface =~ "Team · qa · Idle"
    assert surface =~ "traces clear"
    assert surface =~ "[t Message]"
    assert surface =~ "[c Stop member]"
    refute surface =~ "Stop unavailable"

    narrow = screen_at(state, %Frame{width: 64, height: 20})
    assert narrow =~ "[t Message]"
    assert narrow =~ "[c Stop member]"

    hidden = press(state, "esc")
    timer = TaskPanel.cache(hidden).timer
    assert is_reference(timer)
    polling = TaskPanel.tick(hidden, parent, timer)
    token = TaskPanel.cache(polling).token
    assert_receive {:tasks_result, ^parent, ^token, :snapshot, {:ok, _}} = reply
    assert {:noreply, idle, render?: false} = TUI.handle_info(reply, polling)
    assert TaskPanel.cache(idle).timer == nil

    instructions = press(state, "v")
    assert screen(instructions) =~ "Inspect the traces"
    assert TaskPanel.cache(instructions).detail.instructions =~ id

    composing = press(state, "t")
    assert screen_at(composing, %Frame{width: 72, height: 22}) =~ "Message qa"
    messaged = composing |> type("double-check") |> press("enter", ["ctrl"]) |> updated()
    assert messaged.modal.notice =~ "Message sent"
    assert {:ok, %{"messages" => messages}} = Team.snapshot(parent)
    assert Enum.any?(messages, &(&1["to"] == "qa" and &1["text"] == "double-check"))

    confirming = press(messaged, "c")
    assert confirming.modal.confirm.prompt =~ "Stop member qa"
    cancelled = confirming |> press("y") |> updated()
    assert cancelled.modal.view == :history
    assert TaskPanel.selected(cancelled).status == "cancelled"
    assert typed(press(cancelled, "down", ["shift"])) == "keep draft"
    assert Scripted.requests(lead) == []
    assert :ok = Team.stop(parent)
  end

  test "a restored roster is history only and does not acquire live controls",
       %{state: state, parent: parent} do
    member = %{
      "name" => "review",
      "profile" => "reviewer",
      "independent" => false,
      "session_id" => "child",
      "task" => "Read the logs",
      "result" => "retained report",
      "status" => "idle",
      "started_at" => "2026-01-01T00:00:00Z",
      "model" => "test:model",
      "paths" => [],
      "usage" => %{"requests" => 1}
    }

    team = %{
      "lead_id" => state.id,
      "id" => "archived",
      "mode" => "swarm",
      "status" => "running",
      "members" => [member],
      "tasks" => []
    }

    assert {:ok, _} = Session.put_document(parent, "lemieux.team", 0, team)
    state = state |> press("f6") |> loaded() |> press("2") |> loaded()

    assert %{agent_type: :team, active?: false, status: "interrupted", elapsed: ""} =
             TaskPanel.selected(state)

    surface = screen_at(state, %Frame{width: 95, height: 32})
    assert surface =~ "retained report"
    refute surface =~ "Stop member"
    refute surface =~ "[t Message]"
    assert press(state, "c").modal.notice =~ "Stop unavailable"
    assert press(state, "t").modal.notice =~ "does not accept steering"
  end

  test "team events during a refresh re-arm the task badge without duplicating live requests",
       %{parent: parent, state: state} do
    test = self()

    state = TaskPanel.reset(state)
    token = TaskPanel.cache(state).token
    assert_receive {:tasks_result, ^parent, ^token, :snapshot, {:ok, %{rows: []}}} = empty

    id =
      launch(parent, [
        fn _ ->
          send(test, :running)
          [{:delay, 60_000} | Scripted.complete("held")]
        end
      ])

    assert_receive :running

    state =
      Enum.reduce(["lemieux.team", "lemieux.team.board"], state, fn namespace, state ->
        entry = Entry.new(:extension_state, %{"namespace" => namespace})
        info(state, {:entry, entry})
      end)

    assert TaskPanel.cache(state).token == token
    assert {:noreply, pending, render?: false} = TUI.handle_info(empty, state)
    refute is_nil(TaskPanel.cache(pending).timer)
    live = pending |> TaskPanel.tick(parent, TaskPanel.cache(pending).timer) |> loaded()
    assert [%{content: title}] = TaskPanel.title(live, 80)
    assert title =~ "Tasks 1"
    assert %{agent_type: :team, agent_id: ^id, running?: true} = row = TaskPanel.selected(live)
    stale = %{row | agent_id: "different session"}
    assert {:error, _} = Tasks.Agents.cancel(parent, stale)
    assert {:error, _} = Tasks.Agents.steer(parent, stale, "stale guidance")
    assert {:ok, _} = Team.inspect_member(parent, "qa", id)
    assert :ok = Team.stop(parent)
  end
end
