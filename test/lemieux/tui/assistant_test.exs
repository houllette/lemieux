defmodule Lemieux.TUI.AssistantTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.Entry
  alias Lemieux.TUI.Screen
  alias Lemieux.TUI.Transcript
  alias Lemieux.TUI.TranscriptPresentation

  test "the committed text replaces any surviving fragments exactly once" do
    entry = assistant("The **complete** answer.\n\n# Details")

    for fragments <- [
          ["**complete** ", "answer.\n\n# Details"],
          ["The ", "answer.\n\n# Details"],
          ["The ", "**complete** "],
          [],
          ["The **complete** answer.\n\n# Details"]
        ] do
      draft = Enum.reduce(fragments, tui(), &delta(&2, entry, &1))
      live = info(draft, {:entry, entry})

      assert [{:model_heading, 1, "Details"}, {:model, ""}, {:model, "The **complete** answer."}] =
               live.lines

      assert live.lines == replay(live, [entry])
      assert info(live, {:entry, entry}) == live
      assert delta(live, entry, "late") == live
      assert info(live, {:finished, :stop}).lines == live.lines
    end
  end

  test "separate answers do not overwrite each other even with the same first words" do
    first = assistant("Answer one")
    second = assistant("Answer two")

    live =
      tui()
      |> delta(first, "Answer ")
      |> info({:entry, first})
      |> delta(second, "Answer ")
      |> info({:entry, second})

    assert [{:model, "Answer two"}, {:model, "Answer one"}] = live.lines
    assert live.lines == replay(live, [first, second])
  end

  test "intervening tool rows survive reconciliation, even when all text was dropped" do
    call = %{"name" => "bash", "id" => "call", "arguments" => %{"command" => "echo Hello"}}
    entry = assistant("Running the command", %{"tool_calls" => [call]})

    for fragments <- [[], ["Running "]] do
      draft = Enum.reduce(fragments, tui(), &delta(&2, entry, &1))

      live =
        draft
        |> info({:tool_call, %{id: "call", name: "bash", arguments: call["arguments"]}})
        |> info({:tool_delta, %{call_id: "call", text: "Hello"}})
        |> info({:entry, entry})

      assert [
               {:tool_output, "call", _, _, "Hello"},
               {:tool_heading, "call", :run, "Running", _, _} | _
             ] = live.lines

      result =
        Entry.new(:tool_result, %{"name" => "bash", "call_id" => "call", "output" => "Hello"})

      assert info(live, {:entry, result}).lines == replay(live, [entry, result])
    end
  end

  test "interruption marks the entire saved attempt and cannot duplicate its text" do
    entry = assistant("Only\npart", %{"partial" => true})
    draft = delta(tui(), entry, "Only")
    assert screen(draft) =~ "Only"
    live = info(draft, {:entry, entry})
    assert live.lines == replay(live, [entry])
    assert [{:interrupted, _}, {:interrupted, "part"}, {:interrupted, "Only"}] = live.lines
  end

  test "a growing line needs no terminal measurements at the live edge" do
    # The width and theme only matter when holding an anchor or painting a frame.
    state = %{lines: [{:model, "a"}], scroll: 0, selection: nil}
    assert Transcript.extend(state, "b").lines == [{:model, "ab"}]
  end

  defp assistant(text, extra \\ %{}) do
    content = [%{"type" => "text", "text" => text}]
    Entry.new(:assistant, Map.put(extra, "content", content))
  end

  defp delta(state, entry, text), do: info(state, {:text_delta, %{id: entry.id, text: text}})

  defp replay(state, entries) do
    view = %{theme: Screen.theme(state), renderers: Screen.renderers(state), width: 80}
    Enum.reverse(TranscriptPresentation.lines(entries, view))
  end
end
