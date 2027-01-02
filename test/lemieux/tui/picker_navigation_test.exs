defmodule Lemieux.TUI.PickerNavigationTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.{Mouse, Resize}
  alias ExRatatui.Frame
  alias Lemieux.CLI.SessionIndex
  alias Lemieux.TUI
  alias Lemieux.TUI.{Screen, Takeover}
  alias Lemieux.TUITest.UpsideDown

  defp resize(state, w, h) do
    assert {:noreply, next} = TUI.handle_event(%Resize{width: w, height: h}, state)
    next
  end

  defp mouse(state, target, kind \\ "down") do
    frame = %Frame{width: state.terminal.width, height: state.terminal.height}
    cell = label_cell(painted_cells(state, frame), target)
    event = %Mouse{kind: kind, button: "left", x: cell.col, y: cell.row}
    assert {:noreply, next} = TUI.handle_event(event, state)
    next
  end

  test "takeovers stay in the transcript when a host places the input above it" do
    state = sized(tui(layout: UpsideDown))
    panes = Screen.panes(state)

    for area <- [Takeover.area(panes, 40), Takeover.tray(panes, 11)] do
      assert area.height >= 11
      assert area.y >= panes.transcript.y
      assert area.y + area.height <= panes.transcript.y + panes.transcript.height
    end

    help = command(state, "/help")
    assert screen_at(help, %Frame{width: 80, height: 24}) =~ "/model"
    assert press(help, "esc").lines == []
  end

  test "priority selection is visible, host filtered, and applied only on the remapped control" do
    tiers = [{"flex", "Flexible delivery"}, {"fast", "Priority service"}]
    session = fake_session(snapshot("01SESSION"), priority_tiers: tiers)

    state =
      tui(
        session: session,
        priority_tiers: tiers,
        keys: %{"f2" => "submit", "enter" => "newline"},
        command_policy: fn
          {:set_priority, "fast"} -> {:deny, "Locked"}
          _ -> :allow
        end
      )
      |> sized()
      |> type("/priority")
      |> press("f2")

    refute screen(state) =~ "Priority service"
    assert screen(state) =~ "f2"
    chosen = mouse(state, "Flex")
    assert screen(chosen) =~ "› Flex"
    refute_received {:set_priority, _}
    tiny = resize(chosen, 16, 5)
    assert press(tiny, "f2").modal
    refute_received {:set_priority, _}
    changed = mouse(chosen, "f2")
    assert changed.modal == nil
    assert_receive {:set_priority, "flex"}
    assert [{:command, %{label: "/priority", value: "Flex", hint: scope}}] = changed.lines
    assert scope =~ "next model request"
  end

  test "resume pages the visible list, distinguishes duplicate names and binds clicks to IDs" do
    owner = self()
    now = DateTime.utc_now()

    sessions =
      for i <- 1..20 do
        %SessionIndex{
          id: "SESSION-#{i}",
          shorthand: "cleanup",
          cwd: "/work",
          at: DateTime.add(now, -i),
          preview: "note #{i}"
        }
      end

    resume = fn id, _ ->
      send(owner, {:resumed, id})
      {:error, :already_open}
    end

    state =
      tui(sessions: sessions, cwd: "/work", resume_session: resume)
      |> resize(48, 16)
      |> command("/resume")

    chosen = mouse(state, "note 3")
    assert chosen.modal.index == 2
    assert screen_at(chosen, %Frame{width: 48, height: 16}) =~ "SESSION-3"
    assert mouse(chosen, "All sessions").modal.scope == :all
    rolled = mouse(chosen, "note 3", "scroll_down")
    assert rolled.modal.index > chosen.modal.index
    assert press(state, "page_down").modal.index > 2
    assert press(resize(chosen, 12, 5), "enter").modal
    refute_received {:resumed, _}
    assert mouse(chosen, "Resume]").modal == nil
    assert_receive {:resumed, "SESSION-3"}
    assert_receive {:resume_result, "SESSION-3", {:error, :already_open}}
  end
end
