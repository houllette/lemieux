defmodule Lemieux.TUI.CommandResultTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.TUI.{Effects, RichText, Theme, Transcript, Width}

  defmodule CustomVerify do
    @moduledoc false
    @behaviour Lemieux.Conversation.Command

    alias Lemieux.Conversation.Dispatch

    @impl true
    def spec do
      %{
        name: "verify",
        description: "verify a ticket",
        accepts_arguments?: true,
        action: {:ticket_check, nil}
      }
    end

    @impl true
    def parse(input, _conversation), do: [{:ticket_check, input}]

    @impl true
    def perform(acc, host, {:ticket_check, "later"}) do
      Dispatch.run(acc, host, fn ->
        Dispatch.said(host, "check finished", "verify on · Ticket 2", "Open the ticket")
      end)
    end

    def perform(acc, host, {:ticket_check, ticket}),
      do: Dispatch.say(acc, host, "check #{ticket}", ticket)
  end

  test "host replacements choose their value and hint without losing matching words in the data" do
    session = fake_session(snapshot("01SESSION"))
    state = tui(session: session, commands: [CustomVerify])
    direct = command(state, "/verify Ticket 1")
    assert [{:command, %{label: "/verify", value: "Ticket 1", hint: nil}} | _] = direct.lines

    waiting = command(state, "/verify later")
    assert_receive {:command_answer, _} = reply
    assert {:noreply, result} = Lemieux.TUI.handle_info(reply, waiting)

    assert [
             {:command,
              %{label: "/verify", value: "verify on · Ticket 2", hint: "Open the ticket"}}
             | _
           ] = result.lines

    switched = %{waiting | session: self()}
    assert {:noreply, ^switched} = Lemieux.TUI.handle_info(reply, switched)
  end

  test "the result replaces command echoes but keeps history, with a single gap to ordinary chat" do
    state = tui() |> Transcript.say(:model, "First") |> command("/name Cleanup")

    assert [
             {:command, %{label: "Name", value: "Cleanup", hint: hint}},
             {:space, ""},
             {:model, "First"}
           ] = state.lines

    assert hint =~ "--resume"
    assert "/name Cleanup" in state.history.entries
    assert state.conversation.pending_context == []

    assert [{:you, "Continue"}, {:space, ""}, {:command, _} | _] =
             Transcript.say(state, :you, "Continue").lines

    second = command(state, "/theme light")

    assert [{:command, %{label: "Theme", value: "light"}}, {:space, ""}, {:command, _} | _] =
             second.lines
  end

  test "labels, literal arguments and next steps stay distinct on narrow and monochrome screens" do
    name = "檔案 e\u0301  **literal**  handling"

    assert {:noreply, draft} =
             Lemieux.TUI.handle_event(%ExRatatui.Event.Paste{content: "/name " <> name}, tui())

    state = press(draft, "enter")
    assert [{:command, %{value: ^name}}] = state.lines

    for theme <- [Theme.light(), Theme.mono()], width <- [12, 27, 48, 80] do
      [first | _] = lines = RichText.lines(state.lines, width, theme)
      assert :bold in hd(first.spans).style.modifiers
      assert Enum.all?(lines, &(Width.of(text(&1)) <= width))

      refute Enum.any?(lines, fn line ->
               Enum.any?(line.spans, &(:italic in &1.style.modifiers))
             end)

      assert String.replace(Enum.map_join(lines, &text/1), " ", "") =~
               "檔案e\u0301**literal**handling"
    end

    [ordinary] = RichText.lines([{:lmx, "An ordinary notice"}], 48)
    assert :italic in hd(ordinary.spans).style.modifiers
  end

  test "invalid input names the command and keeps the actionable syntax" do
    invalid = command(tui(), "/verify bad")
    assert [{:command, %{label: "/verify", tone: :warning}}] = invalid.lines
    assert screen(invalid) =~ "/verify [on | off]"
    denied = tui(command_policy: fn _ -> {:deny, "locked"} end) |> command("/name Test")
    assert [{:command, %{tone: :warning, value: "locked"}}] = denied.lines
    assert denied.appearance.name == nil
  end

  test "local changes and clipboard failures return one labeled result, without a chat echo" do
    session = fake_session(snapshot("01SESSION"), fast_modes: ["fast"])
    state = tui(session: session, fast_modes: ["fast"]) |> command("/fast on")
    assert_receive {:set_fast_mode, "on"}
    assert [{:command, %{label: "/fast", value: "On", hint: scope}}] = state.lines
    assert scope =~ "next model request"
    assert scope =~ "may cost more"
    assert ["/fast on"] = state.history.entries

    clipboard = command(tui(), "/copy")
    assert [{:command, %{label: "/copy", value: missing}}] = clipboard.lines
    assert missing =~ "no agent response"
  end

  test "receipts keep the conversation's next-turn notes and distinguish paths from instructions" do
    path = "draft · copy.md"
    saved = Effects.fold(tui(), {:memory_saved, path, "Review pull requests"})
    assert [{:command, %{label: "/memory", value: ^path}}] = saved.lines
    assert [note] = saved.conversation.pending_context
    assert note =~ "Review pull requests"
    exported = Effects.answer(tui(), {:export_result, {:ok, path}})
    assert [{:command, %{label: "/export", value: ^path, hint: hint}}] = exported.lines
    assert hint =~ "Markdown"
    assert exported.conversation.pending_context == []
  end

  test "a long destination wraps at path boundaries and keeps the filename legible" do
    path = "/tmp/workspaces/slash-command-preview/notes-export.md"
    saved = Effects.answer(tui(), {:export_result, {:ok, path}})
    [first, last | _] = RichText.lines(saved.lines, 52)
    assert text(first) =~ "/tmp/workspaces/slash-command-preview/"
    assert String.trim(text(last)) == "notes-export.md"
    assert [{:command, %{value: ^path}}] = saved.lines
  end

  test "undo separates outcomes without splitting punctuation inside a filename" do
    report = %{
      turn: 3,
      restored: ["draft · old.md"],
      deleted: ["scratch"],
      conflicts: [%{path: "local.ex", reason: "edited"}],
      unrestorable: [],
      next: 2
    }

    state = Effects.fold(tui(), {:undo_result, {:ok, report}})
    assert [{:command, %{label: "/undo", value: value, tone: :warning, hint: hint}}] = state.lines
    assert value =~ "undid turn 3\nrestored draft · old.md\ndeleted scratch\nleft alone"
    assert hint =~ "/undo again"
    assert state.conversation.pending_context != []
  end

  test "a rewind shows each conflict but offers a retry only on the last undo" do
    reports =
      for turn <- [3, 2] do
        %{
          turn: turn,
          restored: [],
          deleted: [],
          conflicts: [%{path: "draft-#{turn}.md", reason: "edited"}],
          unrestorable: [],
          next: turn - 1
        }
      end

    state = Effects.fold(tui(), {:rewind_result, {:ok, reports}})

    assert [
             {:command, %{label: "/rewind", value: last, hint: hint}},
             {:space, ""},
             {:command, %{label: "/rewind", value: earlier, hint: nil}}
           ] = state.lines

    assert earlier =~ "draft-3.md"
    assert last =~ "draft-2.md"
    assert hint =~ "/undo --force"
    assert hint =~ "undoes turn 1"
  end

  test "taking back a steer leaves only the result in the transcript" do
    result = command(tui(), "/unsteer")
    assert [{:command, %{label: "/unsteer", value: "no steer is waiting"}}] = result.lines
    assert "/unsteer" in result.history.entries
  end

  test "feedback receipts separate the ID from visibility and do not repeat the note" do
    id = "fb_01EXAMPLE"
    saved = Effects.answer(tui(), {:feedback_result, {:ok, id}})

    assert [
             {:command,
              %{label: "/feedback", value: "Note captured", fields: [{"ID", ^id}], hint: hint}}
           ] =
             saved.lines

    assert hint =~ "outside this conversation"
    assert saved.conversation.pending_context == []
    assert saved.lines |> RichText.lines(46) |> Enum.map(&text/1) |> Enum.at(1) =~ id

    submitted = Effects.answer(tui(), {:bug_submit_result, {:ok, "https://example.test/42"}})

    assert [
             {:command,
              %{value: "Bug report submitted", fields: [{"Issue", "https://example.test/42"}]}}
           ] =
             submitted.lines
  end

  test "opportunity results distinguish an empty assessment, saved IDs and failure" do
    empty = Effects.answer(tui(), {:opportunities_result, {:ok, []}})

    assert [{:command, %{label: "/reflect", value: "No feedback recorded", tone: :normal}}] =
             empty.lines

    stored = Effects.answer(tui(), {:opportunities_result, {:ok, ["fb_one", "fb_two"]}})

    assert [
             {:command,
              %{value: "2 opportunities recorded", fields: [{"Feedback", "fb_one\nfb_two"}]}}
           ] =
             stored.lines

    failed = Effects.answer(tui(), {:opportunities_result, {:error, :eacces}})
    assert [{:command, %{label: "/reflect", tone: :warning, value: reason}}] = failed.lines
    assert reason =~ "could not record"
  end

  test "model and effort changes show exact values under one label" do
    model = Effects.fold(tui(), {:model_changed, "test:model", "test:Other"})
    assert [{:command, %{label: "Model", value: "test:Other"}}] = model.lines
    assert model.conversation.model == "test:Other"

    effort = Effects.fold(tui(), {:reasoning_effort_changed, "default", "high"})
    assert [{:command, %{label: "Effort", value: "high"}}] = effort.lines
    assert effort.conversation.reasoning_effort == "high"
  end

  test "a delegated tool keeps its availability note and a direct change reports only the switch" do
    tool = %{name: "subagents", source: :local, enabled?: true, deferred_until: 5}
    session = fake_session(snapshot("01SESSION"), tool_statuses: [tool])
    state = tui(session: session)
    status = command(state, "/subagents")
    assert [{:command, %{label: "/subagents", value: "On", hint: note}}] = status.lines
    assert note =~ "after 5 requests"
    assert note =~ "/subagents on"

    changed = command(state, "/delegate off")
    assert_receive {:set_tool_access, ["subagents"], false}
    assert [{:command, %{label: "/subagents", value: "Off", hint: nil}}] = changed.lines
  end

  test "an asynchronous command notice is bound to its original session" do
    session = fake_session(snapshot("01SESSION"))
    state = tui(session: session)
    reply = {:command_answer, {{session, state.id}, "/verify", "Enabled"}}
    switched = %{state | session: self()}
    assert {:noreply, ^switched} = Lemieux.TUI.handle_info(reply, switched)
    assert {:noreply, ready} = Lemieux.TUI.handle_info(reply, state)
    assert [{:command, %{label: "/verify", value: "Enabled"}}] = ready.lines
  end

  defp text(line), do: Enum.map_join(line.spans, & &1.content)
end
