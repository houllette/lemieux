defmodule Lemieux.TUI.SnippetsTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport
  alias ExRatatui.Style
  alias ExRatatui.Text.Span
  alias Lemieux.TUI.{Blocks, RichText, Screen, Selection, Snippets, Theme, Transcript}

  test "selection omits frames, rejoins wrapping and retains source whitespace" do
    source = "\tbox ─ 42\n\n  中🙂 with a long tail  "
    rows = Blocks.rows("```text\n" <> source <> "\n```", Theme.dark()) |> RichText.lines(12)
    view = %{rows: rows, bottom: 0}
    selection = Selection.start({length(rows) - 1, 0}) |> Selection.extend({0, 40})
    assert Selection.text(selection, view) == source
    refute Selection.text(selection, view) =~ "╭─ text"
  end

  test "a release copies the full block and a drag copies only its selected source" do
    owner = self()

    state =
      tui(
        clipboard: fn text ->
          send(owner, {:copied, text})
          :ok
        end
      )
      |> sized()
      |> Transcript.say(:model, "before\n```text\n  hello\nworld\n```\nafter")
      |> Transcript.finish_line()

    # The frame is clickable, but contributes no characters to a drag.
    clicked = events(state, [{"down", 4, 2}, {"up", 4, 2}])
    assert_receive {:copied, "  hello\nworld"}
    assert clicked.terminal.feedback.text =~ "copied 13 characters"
    _dragged = events(state, [{"down", 3, 3}, {"drag", 7, 3}, {"up", 7, 3}])
    assert_receive {:copied, "hello"}
  end

  test "an unfinished block copies only the source currently available" do
    owner = self()

    state =
      tui(
        clipboard: fn text ->
          send(owner, {:copied, text})
          :ok
        end
      )
      |> sized()
      |> Transcript.say(:model, "```markdown\n# partial")

    _clicked = events(state, [{"down", 3, 1}, {"up", 3, 1}])
    assert_receive {:copied, "# partial"}
  end

  test "adjacent blocks, literal fences and a narrow wrapped block keep their own source" do
    source = "  中🙂 long source\n```literal\n\tend  "
    rows = Blocks.rows("````markdown\n" <> source <> "\n````\n```text\nother\n```", Theme.dark())
    renderer = &RichText.lines([&1], 10)
    assert {:snippet, _, "other"} = Snippets.at(Enum.reverse(rows), {1, 0}, renderer)
    assert {:snippet, _, ^source} = Snippets.at(Enum.reverse(rows), {4, 0}, renderer)
    [wide] = RichText.lines([{:model_code, nil, "中🙂", nil}], 10)
    selection = Selection.start({0, 2}) |> Selection.extend({0, 3})
    assert Selection.text(selection, %{rows: [wide], bottom: 0}) == "🙂"
  end

  test "a whole-block clipboard failure never shows successful copy feedback" do
    state =
      tui(clipboard: fn _text -> {:error, :unsupported_transport} end)
      |> sized()
      |> Transcript.say(:model, "```text\nsource\n```")
      |> Transcript.finish_line()

    failed = events(state, [{"down", 3, 1}, {"up", 3, 1}])
    assert screen(failed) =~ "no clipboard"
    refute screen(failed) =~ "copied 6 characters"
  end

  test "Snippets.render coalesces equal-style spans and Screen.adapt skips :copy.cells" do
    rgb_a = %Style{fg: {:rgb, 10, 20, 30}}
    rgb_b = %Style{fg: {:rgb, 40, 50, 60}}
    spans = [Span.new("hello", style: rgb_a), Span.new("world", style: rgb_b)]

    [line] = Snippets.render("helloworld", spans, 20, {:rgb, 1, 2, 3})
    assert length(line.spans) == 2
    assert Enum.map(line.spans, & &1.content) == ["hello", "world"]
    assert length(line.copy.cells) == 10

    state =
      tui(theme: "light")
      |> sized()
      |> put_in([Access.key!(:terminal), :colours], :ansi256)
      |> Map.put(:lines, [{:model_code, "elixir", "helloworld", spans}])

    widgets = Screen.render(state, %ExRatatui.Frame{width: 80, height: 24}, fn _panes -> [] end)

    {%ExRatatui.Widgets.Paragraph{text: [rendered_line | _]}, _rect} =
      Enum.find(widgets, fn
        {%ExRatatui.Widgets.Paragraph{text: [%ExRatatui.Text.Line{spans: [_, _]} | _]}, _rect} ->
          true

        _other ->
          false
      end)

    # Rendered spans had their RGB colors adapted to indexed 256-color palette,
    # and :copy metadata was stripped rather than recursively walked.
    assert Enum.all?(rendered_line.spans, &match?({:indexed, _}, &1.style.fg))
    refute Map.has_key?(rendered_line, :copy)
  end
end
