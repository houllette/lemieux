defmodule Lemieux.TUI.SnippetsTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport
  alias ExRatatui.Style
  alias ExRatatui.Text.Span
  alias Lemieux.TUI.{Blocks, RichText, Screen, Selection, Snippets, Theme, Transcript}

  test "resume reserves You blocks and input history for authored text" do
    text = "Plan this team effort."
    generated = Lemieux.Entry.new(:user, %{"text" => text}, meta: %{"authored_ranges" => []})
    typed = Lemieux.Entry.new(:user, %{"text" => text})
    session = fake_session(snapshot("02PLANNER", [generated, typed]))

    {:ok, state} = Lemieux.TUI.mount(test_mode: {90, 24}, start: fn -> {:ok, session} end)
    assert state.history.entries == [text]
    assert Enum.count(state.lines, &(&1 == {:you, text})) == 1
    assert {:lmx, text} in state.lines
  end

  test "a live and reopened prompt is one literal, word-wrapped block with clean copy" do
    alias Lemieux.TUI.{Renderer, TranscriptPresentation, Width}
    source = "hello **world**\n\n\t  中🙂 text  \n\na-long-unbroken-word"
    live = Transcript.say(tui(), :you, source)
    entry = Lemieux.Entry.new(:user, %{"text" => source})
    view = %{theme: Theme.dark(), renderers: Renderer.builtin(), width: 12}
    rows = TranscriptPresentation.lines([entry], view)
    assert Enum.reverse(live.lines) == rows

    for theme <- [Theme.dark(), Theme.light(), Theme.mono()], width <- [1, 10, 12, 80] do
      rendered = RichText.lines(rows, width, theme)
      texts = Enum.map(rendered, &Enum.map_join(&1.spans, fn span -> span.content end))
      assert Enum.all?(texts, &(Width.of(&1) <= width))
      assert Enum.count(texts, &String.starts_with?(&1, "╭")) == 1
      assert Enum.count(texts, &String.starts_with?(&1, "╰")) == 1
      if width >= 10, do: assert(hd(texts) =~ "You")
      if width == 12, do: assert(Enum.at(texts, 1) == "hello ")
      selection = Selection.start({length(rendered) - 1, 0}) |> Selection.extend({0, width})
      assert Selection.text(selection, %{rows: rendered, bottom: 0}) == source
      renderer = &RichText.lines([&1], width, theme)
      assert {:snippet, _, ^source} = Snippets.at(live.lines, {1, 0}, renderer)
    end
  end

  test "clicking a submitted prompt copies that message only" do
    state =
      tui(clipboard: copying())
      |> sized()
      |> Transcript.say(:you, "first")
      |> Transcript.say(:you, "second")

    _clicked = events(state, [{"down", 2, 5}, {"up", 2, 5}])
    assert_receive {:copied, "second"}
  end

  test "reopening a prompt with attached context copies only what the person wrote" do
    alias Lemieux.TUI.{Effects, TranscriptPresentation}

    source = "explain this\n\n  λ"
    text = "shell output 中\nsecond line\n\n" <> source
    opts = Effects.prompt_options(text, source)

    entry =
      Lemieux.Entry.new(:user, %{"text" => text},
        meta: %{"authored_ranges" => opts[:authored_ranges]}
      )

    view = %{theme: Theme.dark(), renderers: %{}, width: 40}
    rows = TranscriptPresentation.lines([entry], view)
    assert Enum.take(rows, -3) == Snippets.message(source)
    assert {:lmx, "second line"} in rows
    renderer = &RichText.lines([&1], 40, Theme.dark())
    assert {:snippet, _, ^source} = Snippets.at(Enum.reverse(rows), {1, 0}, renderer)

    unrelated = %{entry | meta: %{"authored_ranges" => [[2, byte_size(text) - 2]]}}
    assert TranscriptPresentation.lines([unrelated], view) == Snippets.message(text)
  end

  test "selection omits frames, rejoins wrapping and retains source whitespace" do
    source = "\tbox ─ 42\n\n  中🙂 with a long tail  "
    rows = Blocks.rows("```text\n" <> source <> "\n```", Theme.dark()) |> RichText.lines(12)
    view = %{rows: rows, bottom: 0}
    selection = Selection.start({length(rows) - 1, 0}) |> Selection.extend({0, 40})
    assert Selection.text(selection, view) == source
  end

  test "a release copies the full block and a drag copies only its selected source" do
    state =
      tui(clipboard: copying())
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
    state =
      tui(clipboard: copying())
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
