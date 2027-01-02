defmodule Lemieux.TUI.EffectsTest do
  @moduledoc """
  The effects the screen performs differently from other hosts: `/help`'s key
  table and `/resume`'s listing, and the host fields it hands the shared
  dispatcher.
  """

  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.CLI.SessionIndex
  alias Lemieux.TUI.Effects
  alias Lemieux.TUI.Keys
  alias Lemieux.TUI.Lifecycle

  defp perform(state, effect) do
    assert {:noreply, state} = Effects.run(state, [effect])
    state
  end

  defp position(text, part) do
    case :binary.match(text, part) do
      {start, _length} -> start
      :nomatch -> flunk("#{inspect(part)} is not in:\n#{text}")
    end
  end

  defp sessions do
    now = DateTime.utc_now()

    [
      %SessionIndex{
        id: "01OLDHERE",
        shorthand: "old-here",
        at: DateTime.add(now, -5 * 86_400),
        updated_at: DateTime.add(now, -3 * 86_400),
        cwd: "/work/here",
        model: "test:model",
        preview: "fix the flaky tests"
      },
      %SessionIndex{
        id: "01NEWHERE",
        shorthand: "new-here",
        at: DateTime.add(now, -86_400),
        updated_at: DateTime.add(now, -120),
        cwd: "/work/here",
        preview: "add a --cwd flag"
      },
      %SessionIndex{
        id: "01ELSEWHERE",
        shorthand: "elsewhere",
        at: DateTime.add(now, -60),
        updated_at: DateTime.add(now, -60),
        cwd: "/work/other",
        preview: "another repository"
      }
    ]
  end

  test "catalog status belongs to the currently selected model, provider and effort" do
    state = tui(models: ["test:one", "test:two"], providers: ["test"], efforts: ["low", "high"])
    state = put_in(state.conversation.model, "test:one")
    model = screen(perform(state, :model_status))
    assert model =~ "Model  one"
    assert model =~ "2 available for this provider"
    provider = screen(perform(state, :provider_status))
    assert provider =~ "Provider  test"
    assert provider =~ "1 available · /provider"
    assert screen(perform(state, :reasoning_effort_status)) =~ "2 available · /effort"
    none = put_in(state.catalog.efforts, [])
    assert screen(perform(none, :reasoning_effort_status)) =~ "No reasoning effort levels"
  end

  test "session changes respect host capabilities and an outstanding switch" do
    state = tui()
    assert lmx_text(Lifecycle.new_session(state)) =~ "new sessions are not available"
    assert lmx_text(Lifecycle.resume_session(state, "id")) =~ "resume is not available"

    assert lmx_text(Lifecycle.restart(state, model: "test:one", effort: "low")) =~
             "--model test:one --effort low"

    busy = put_in(state.resume.busy?, true)
    assert lmx_text(Lifecycle.new_session(busy)) =~ "already switching sessions"
    assert lmx_text(Lifecycle.resume_session(busy, "id")) =~ "already resuming"
    holder = %{process: "other", os_pid: 9, host: "host", since: "yesterday"}

    assert Lifecycle.describe({:error, {:session_locked, holder}}) =~
             "other pid 9 on host since yesterday"

    assert Lifecycle.describe({:session_locked, %{}}) =~ "another lmx"
  end

  test "switching failures reach the screen and leave it ready to try again" do
    for {failed, reason} <- [
          {fn -> raise "denied" end, "denied"},
          {fn -> exit(:closed) end, :closed}
        ] do
      state = tui(new_session: fn _ -> failed.() end, resume_session: fn _, _ -> failed.() end)
      opening = Lifecycle.new_session(state)
      assert_receive {:new_result, {:error, ^reason}} = reply
      assert {:noreply, ready} = Lemieux.TUI.handle_info(reply, opening)
      refute ready.resume.busy?
      assert lmx_text(ready) =~ "could not start a new session"

      resuming = Lifecycle.resume_session(ready, "id")
      assert_receive {:resume_result, "id", {:error, ^reason}} = reply
      assert {:noreply, ready} = Lemieux.TUI.handle_info(reply, resuming)
      refute ready.resume.busy?
      assert lmx_text(ready) =~ "could not resume"
    end
  end

  test "out-of-band tool status stays off the transcript and clearing preserves typed history" do
    state = tui(history: ["typed"], lines: [{:model, "old"}], scroll: 2)
    assert Effects.fold(state, {:mcp_status, []}) == state
    assert Effects.fold(state, {:mcp_result, :reload, :ok}) == state
    cleared = Lifecycle.cleared(put_in(state.history.index, 0))
    assert cleared.lines == []
    assert cleared.scroll == 0
    assert cleared.history.entries == ["typed"]
    assert cleared.history.index == nil
  end

  describe "/resume" do
    test "opens this folder and switches scope without losing the search" do
      state = tui(sessions: sessions(), cwd: "/work/here") |> command("/resume")
      text = screen(state)
      assert state.modal.scope == :here
      assert text =~ "This folder"
      assert position(text, "new-here") < position(text, "old-here")
      assert text =~ "2m ago"
      assert text =~ "add a --cwd flag"
      refute text =~ "another repository"

      searched = type(state, "repo")
      assert screen(searched) =~ "No matching sessions"
      all = press(searched, "tab")
      assert all.modal.scope == :all
      assert screen(all) =~ "/work/other"
      refute screen(all) =~ "new-here"
      back = press(all, "back_tab", ["shift"])
      assert back.modal.scope == :here
      assert back.modal.query == "repo"
      assert press(back, "esc").modal == nil
    end

    test "all shows directory context and sorts by last activity" do
      state = tui(sessions: sessions(), cwd: "/work/here") |> command("/resume all")
      assert state.modal.scope == :all
      text = screen(state)
      assert position(text, "elsewhere") < position(text, "new-here")
    end

    test "unknown directories stay reachable from the empty folder tab" do
      unknown = Enum.map(sessions(), &%{&1 | cwd: nil})
      state = tui(sessions: unknown, cwd: "/work/here") |> perform(:resume_status)

      assert screen(state) =~ "No previous sessions in this folder"
      all = press(state, "tab")
      assert screen(all) =~ "elsewhere"
      assert screen(all) =~ "directory unknown"
    end

    test "leaves out the session on screen and compares normalized paths" do
      text =
        tui(sessions: sessions(), cwd: "/work/here/../here", id: "01NEWHERE")
        |> perform(:resume_status)
        |> screen()

      refute text =~ "new-here"
      assert text =~ "old-here"
    end

    test "preserves the selected ID across initial index refresh and reordering" do
      [old, new, _] = sessions()
      reordered = [%{old | updated_at: DateTime.utc_now()}, new]

      for full <- [sessions(), reordered] do
        state = tui(sessions: sessions(), cwd: old.cwd)
        state = put_in(state.resume.list_all, fn -> {:ok, full} end)
        opened = state |> command("/resume") |> press("down")
        assert_receive {:resume_picker_index, _, _} = loaded
        assert {:noreply, ready} = Lemieux.TUI.handle_info(loaded, opened)
        assert Enum.at(ready.modal.matches, ready.modal.index).id == old.id
      end
    end

    test "losing the selected session requires a fresh choice before Enter" do
      [old, new, _] = sessions()
      state = tui(sessions: sessions(), cwd: old.cwd)
      state = put_in(state.resume.list_all, fn -> {:ok, [new]} end)
      opened = state |> command("/resume") |> press("down")
      assert_receive {:resume_picker_index, _, _} = loaded
      assert {:noreply, ready} = Lemieux.TUI.handle_info(loaded, opened)
      assert screen(ready) =~ "Selection no longer available"
      assert press(ready, "enter").modal == ready.modal
      assert press(ready, "down").modal.index == 0
    end

    test "loads and scrolls the full index, then resumes the selected ID" do
      owner = self()
      [entry | _] = sessions()

      many =
        for n <- 1..80 do
          %{
            entry
            | id: "SESSION-#{n}",
              shorthand: "shared name",
              updated_at: DateTime.add(entry.at, -n)
          }
        end

      start = fn id, _subscriber ->
        send(owner, {:selected, id})
        {:error, :already_open}
      end

      list = fn -> {:ok, many ++ [hd(many)]} end
      state = tui(cwd: entry.cwd, resume_session: start)
      state = put_in(state.resume.list_all, list)
      opened = command(state, "/resume")
      assert_receive {:resume_picker_index, _, _} = loaded
      assert {:noreply, ready} = Lemieux.TUI.handle_info(loaded, opened)
      assert length(ready.modal.matches) == 80
      scrolled = Enum.reduce(1..70, ready, fn _, ui -> press(ui, "down") end)
      assert screen(scrolled) =~ "71/80"
      assert press(scrolled, "enter").modal == nil
      assert_receive {:selected, "SESSION-71"}
      assert_receive {:resume_result, "SESSION-71", {:error, :already_open}}

      busy = put_in(ready.conversation.busy?, true)
      assert screen(press(busy, "enter")) =~ "cancel or wait for this turn"
      refute_received {:selected, _}
    end
  end

  describe "/help" do
    test "puts navigation and editor bindings in the Keys section" do
      state = tui() |> command("/help") |> press("tab")
      assert state.modal.tab == "Keys"

      assert Enum.any?(
               state.modal.rows,
               &(&1.label == "ctrl-c" and &1.summary =~ "cancel the turn")
             )

      assert Enum.any?(
               state.modal.rows,
               &(&1.label == "!command" and &1.summary =~ "run a shell command")
             )
    end

    # The configured table, so a remapped key is listed where it now is.
    test "lists a remapped key where the host put it" do
      keys = Keys.from_map!(%{"ctrl-x" => "interrupt"})
      state = tui(keys: keys) |> command("/help") |> press("tab")

      assert Enum.any?(
               state.modal.rows,
               &(&1.label == "ctrl-c, ctrl-x" and &1.summary =~ "cancel the turn")
             )
    end
  end
end
