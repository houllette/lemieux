defmodule Lemieux.TUI.CommandResultTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.TUI.{RichText, Theme, Transcript, Width}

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

  defp text(line), do: Enum.map_join(line.spans, & &1.content)
end
