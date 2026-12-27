defmodule Lemieux.TUI.TranscriptSelectionTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.CellSession
  alias ExRatatui.Event.Mouse
  alias ExRatatui.Frame
  alias ExRatatui.Widgets.Block.Title, as: BlockTitle
  alias ExRatatui.Widgets.Paragraph
  alias ExRatatui.Widgets.Textarea
  alias Lemieux.Entry
  alias Lemieux.ID.Shorthand
  alias Lemieux.TUI
  alias Lemieux.TUI.Selection

  @frame %Frame{width: 80, height: 24}

  describe "the screen" do
    test "wraps the draft and grows to five text rows before scrolling" do
      state = tui()
      :ok = ExRatatui.textarea_insert_str(state.input, String.duplicate("word ", 90))

      [{_transcript, transcript}, {_status, _}, {%Textarea{} = input, composer}] =
        TUI.render(state, @frame)

      assert input.wrap_mode == :word_or_glyph
      assert composer.height == 7
      assert transcript.height == 16
      assert typed(state) == String.duplicate("word ", 90)

      :ok = ExRatatui.textarea_set_value(state.input, "short\nsecond")
      [{_, _}, {_, _}, {_, composer}] = TUI.render(state, @frame)
      assert composer.height == 4
    end

    test "up and down move through draft lines while Alt+Up still browses history" do
      state = tui(history: ["older prompt"])
      :ok = ExRatatui.textarea_insert_str(state.input, "first\nsecond")
      assert caret(state) == {1, 6}

      above = press(state, "up")
      assert caret(above) == {0, 5}
      assert typed(above) == "first\nsecond"

      below = press(above, "down")
      assert caret(below) == {1, 5}
      assert typed(press(below, "up", ["alt"])) == "older prompt"

      :ok = ExRatatui.textarea_set_value(state.input, "first\nsecond")
      top = state |> press("up")
      oldest = press(top, "up")
      assert typed(oldest) == "older prompt"
      assert typed(press(oldest, "down")) == "first\nsecond"
    end

    test "down on the current draft moves the caret to its end" do
      state = tui() |> type("current draft") |> press("home")
      assert caret(state) == {0, 0}
      moved = press(state, "down")
      assert caret(moved) == {0, 13}
      assert typed(moved) == "current draft"

      multiline = tui() |> type("first\nsecond") |> press("home")
      assert caret(multiline) == {1, 0}
      assert caret(press(multiline, "down")) == {1, 6}
    end

    test "is laid out to fill the frame, and nothing is drawn outside it" do
      widgets = TUI.render(tui(), @frame)

      assert [_, _, {%Textarea{}, input}, {%Paragraph{wrap: true}, hint}] = widgets
      assert hint.x == input.x + 1
      assert hint.y == input.y + 1
      assert hint.width == input.width - 2

      for {_widget, rect} <- widgets do
        assert rect.x + rect.width <= @frame.width
        assert rect.y + rect.height <= @frame.height
      end

      # The three panes tile the height rather than overlapping: a transcript
      # drawn under the input box is the bug this catches.
      assert widgets
             |> Enum.take(3)
             |> Enum.map(fn {_widget, rect} -> {rect.y, rect.height} end)
             |> Enum.sort()
             |> Enum.reduce(0, fn {y, height}, next ->
               assert y == next
               y + height
             end) == @frame.height
    end

    test "puts the status below the input" do
      [
        {%Paragraph{}, transcript_rect},
        {%Paragraph{}, status_rect},
        {%Textarea{}, input_rect},
        {%Paragraph{wrap: true}, _hint_rect}
      ] = TUI.render(tui(), @frame)

      assert input_rect.y == transcript_rect.y + transcript_rect.height
      assert status_rect.y == input_rect.y + input_rect.height
    end

    # The id stays out of the header for the reason it always did — nobody can
    # act on a ULID — and the name goes in for the reason the id could not:
    # it is the argument `--resume` takes tomorrow.
    test "shows the session name, provider, model, and effort, but never the raw id" do
      rendered = screen(tui())

      assert rendered =~
               "#{app_label()} · #{Shorthand.of("01SESSION")} · test · model · effort default"

      refute rendered =~ "01SESSION"
    end

    test "uses copy-friendly horizontal transcript rails without lateral border glyphs" do
      {%Paragraph{block: block}, _rect} = Elixir.List.first(TUI.render(tui(), @frame))

      assert block.borders == [:top]
      assert block.padding == {1, 1, 0, 0}
    end
  end

  # Capturing the mouse for the wheel takes the terminal's own drag selection
  # with it, so the screen selects for itself. These drive the real event
  # handlers; `Lemieux.TUI.SelectionTest` covers the arithmetic.
  describe "selecting transcript text" do
    test "a plain click opens a rendered Markdown link while dragging still selects" do
      owner = self()
      opener = fn target -> send(owner, {:opened, target}) end

      state =
        sized(tui(lines: [{:model, "Visit [Google](https://google.com)"}], open_link: opener))

      clicked = events(state, [{"down", 10, 1}, {"up", 10, 1}])
      assert_receive {:opened, "https://google.com"}
      assert clicked.selection == nil

      dragged = events(state, [{"down", 10, 1}, {"drag", 16, 1}, {"up", 16, 1}])
      assert dragged.selection
      refute_receive {:opened, "https://google.com"}
    end

    test "a code-styled command is inert while the adjacent local doc opens" do
      owner = self()
      opener = fn target -> send(owner, {:opened, target}) end

      state =
        sized(
          tui(
            cwd: File.cwd!(),
            lines: [{:model, "Use `lmx`: docs/getting-started.md"}],
            open_link: opener
          )
        )

      events(state, [{"down", 6, 1}, {"up", 6, 1}])
      refute_receive {:opened, _target}, 20

      events(state, [{"down", 13, 1}, {"up", 13, 1}])
      assert_receive {:opened, target}
      assert target == Path.join(File.cwd!(), "docs/getting-started.md")
    end

    test "an opener failure is a temporary status hint rather than a transcript error" do
      state = tui(lines: [{:model, "[guide](https://example.com)"}])

      assert {:noreply, failed} =
               TUI.handle_info({:open_link_result, {:error, {:opener_failed, 1}}}, state)

      assert status_row(failed) =~ "could not open link · opener exited 1"
      refute screen(failed) =~ "could not open link:"

      assert {:noreply, cleared} =
               TUI.handle_info({:feedback_expired, failed.terminal.feedback.token}, failed)

      refute status_row(cleared) =~ "could not open link"
    end

    # The frame is 24 high and 80 wide: the transcript pane is rows 0..19 with
    # a one-cell border, so content is screen rows 1..18 and columns 1..78.
    # The window picks the newest rows and the pane paints them from its top,
    # so a short transcript sits at screen row 1 and a full one reaches 18.
    defp picked(state, {from_x, from_y}, {to_x, to_y}) do
      events(state, [{"down", from_x, from_y}, {"drag", to_x, to_y}, {"up", to_x, to_y}])
    end

    defp release(state, {x, y}),
      do: TUI.handle_event(%Mouse{kind: "up", button: "left", x: x, y: y}, state)

    defp copying do
      owner = self()

      fn text ->
        send(owner, {:copied, text})
        :ok
      end
    end

    defp selectable(lines) do
      sized(tui(lines: lines, clipboard: copying()))
    end

    test "a drag copies what it covered, and the pane shows what was taken" do
      state = selectable([{:lmx, "lib/lemieux/session.ex"}])

      selected = picked(state, {1, 1}, {22, 1})

      assert_receive {:copied, "lib/lemieux/session.ex"}
      assert selected.selection
      refute Selection.empty?(selected.selection)
      assert status_row(selected) =~ "copied 22 characters"

      assert {:noreply, cleared} =
               TUI.handle_info({:feedback_expired, selected.terminal.feedback.token}, selected)

      refute status_row(cleared) =~ "copied"
    end

    test "the highlight reaches the drawn frame, keeping the styles under it" do
      state = selectable([{:lmx, "lib/lemieux/session.ex"}])
      selected = picked(state, {1, 1}, {11, 1})

      assert_receive {:copied, "lib/lemieux"}

      [{%Paragraph{text: [line | _rest]}, _rect} | _panes] = TUI.render(selected, @frame)

      # Reversed where the drag was, and the row's own italic kept throughout:
      # a selection that repainted the transcript's semantic styles would hide
      # what somebody is reading closely enough to copy.
      assert Enum.map(line.spans, &{&1.content, &1.style.modifiers}) == [
               {"lib/lemieux", [:italic, :reversed]},
               {"/session.ex", [:italic]}
             ]
    end

    test "a drag across wide cells and a wrap copies exactly the highlighted characters" do
      state = selectable([{:lmx, String.duplicate("a", 74) <> "界bcdef"}])
      drag = events(state, [{"down", 76, 1}, {"drag", 2, 2}])
      assert {:noreply, released} = release(drag, {2, 2})
      assert_receive {:copied, "界bc\nde"}

      for state <- [drag, released] do
        canvas = CellSession.new(80, 24)
        :ok = CellSession.draw(canvas, TUI.render(state, @frame))
        cells = CellSession.take_cells(canvas).cells
        :ok = CellSession.close(canvas)
        selected = cells |> Enum.slice(80, 160) |> Enum.filter(&(:reversed in &1.modifiers))
        assert Enum.map_join(selected, & &1.symbol) == "界bcde"
      end
    end

    test "wrapped text, tool progress, completion and activity height preserve the top row" do
      busy = %{Lemieux.Conversation.new() | busy?: true}
      state = sized(tui(lines: said(75), conversation: busy, started_at: 0))
      state = press(state, "page_up")

      top = fn state ->
        [{%Paragraph{text: [row | _]}, _} | _] = TUI.render(state, @frame)
        Enum.map_join(row.spans, & &1.content)
      end

      anchor = top.(state)
      assert anchor =~ "line "
      call = %{id: "job", name: "bash", arguments: %{"command" => "sleep 10"}}

      result =
        Entry.new(:tool_result, %{"name" => "bash", "call_id" => "job", "output" => "done"})

      events = [
        {:text_delta, String.duplicate("word ", 80)},
        {:tool_call, call},
        {:tool_delta, %{call_id: "job", name: "bash", text: "starting\n"}},
        {:tool_delta, %{call_id: "job", name: "bash", text: "working"}},
        {:entry, result},
        {:finished, :stop}
      ]

      Enum.reduce(events, state, fn event, previous ->
        next = info(previous, event)
        assert top.(next) == anchor, "viewport shifted on #{inspect(event)}"
        next
      end)
    end

    test "a click copies nothing and clears the last selection" do
      state = selectable([{:lmx, "lib/lemieux/session.ex"}])
      selected = picked(state, {1, 1}, {10, 1})
      assert_receive {:copied, _text}

      clicked = picked(selected, {5, 1}, {5, 1})

      refute clicked.selection
      refute_receive {:copied, _text}
    end

    test "a drag outside the transcript selects nothing" do
      state = selectable([{:lmx, "a line"}])

      # Row 21 is the status line; row 22 is inside the input box.
      untouched = picked(state, {4, 21}, {10, 22})

      refute untouched.selection
      refute_receive {:copied, _text}
    end

    # A selection is stored as a distance back from the newest row, so neither
    # scrolling nor the model talking moves it off the text it covers. Both
    # used to drop it, which capped a selection at one screen of a transcript
    # that was standing still.
    test "a selection survives scrolling away from it" do
      state = selectable(for n <- 1..100, do: {:lmx, "row #{n} of the transcript"})

      selected = picked(state, {1, 18}, {40, 18})
      assert_receive {:copied, "row 100 of the transcript"}

      scrolled = press(selected, "page_up")
      assert scrolled.selection == selected.selection
      assert scrolled.scroll > 0

      # Released from where the pane is no longer showing it: copying asks the
      # window for the selection's own rows, not the visible ones.
      assert {:noreply, kept} = release(scrolled, {40, 18})
      assert_receive {:copied, "row 100 of the transcript"}
      assert kept.selection
    end

    test "esc clears the selection, because something has to" do
      state = selectable(for n <- 1..100, do: {:lmx, "line #{n}"})
      selected = picked(state, {1, 18}, {6, 18})
      assert selected.selection

      assert press(selected, "esc").selection == nil
    end

    # The transcript growing underneath a highlight happens on every streamed
    # fragment, and the count of rows that arrived is exactly how far back the
    # selected text moved.
    test "an arriving answer moves the selection with its own text" do
      state = selectable([{:lmx, "the important path"}])
      selected = picked(state, {1, 1}, {18, 1})
      assert_receive {:copied, "the important path"}

      assert {:noreply, grown} =
               TUI.handle_info({:lemieux, "01SESSION", {:text_delta, "new answer"}}, selected)

      assert grown.selection
      refute grown.selection == selected.selection

      assert {:noreply, _state} = release(grown, {18, 1})
      assert_receive {:copied, "the important path"}
    end

    # Dragging past the pane's edge is how a selection covers more rows than
    # the pane has: the alternative is a selection that stops at the border of
    # a transcript you can scroll.
    test "a drag past the top edge scrolls, and keeps selecting" do
      state = selectable(for n <- 1..100, do: {:lmx, "row #{n} of the transcript"})

      dragged =
        events(state, [
          {"down", 40, 18},
          {"drag", 1, 0},
          {"drag", 1, 0},
          {"up", 1, 0}
        ])

      # A wheel notch per drag event, so the scroll still follows the hand
      # rather than running away from it — but covers ground at the rate
      # every other way of scrolling this pane does. A terminal reports a
      # pointer clamped to its own grid, so pushing harder against the top
      # row sends nothing at all; one row per event made a long drag a wrist
      # exercise.
      assert dragged.scroll == 6

      assert_receive {:copied, copied}
      rows = String.split(copied, "\n")

      # Twenty-four rows out of an eighteen-row pane.
      assert length(rows) == 24
      assert hd(rows) == "row 77 of the transcript"
      assert Enum.at(rows, -1) == "row 100 of the transcript"
    end

    # Held still, nothing arrives and nothing moves: the scroll is driven by
    # the drag events a moving hand sends, not by a timer that would carry on
    # to the top of the session while somebody thought about where to let go.
    test "a drag that stays inside the pane does not scroll at all" do
      state = selectable(for n <- 1..100, do: {:lmx, "row #{n} of the transcript"})

      dragged =
        events(state, [
          {"down", 40, 18},
          {"drag", 20, 10},
          {"drag", 10, 4},
          {"up", 10, 4}
        ])

      assert dragged.scroll == 0
    end

    test "a tool result preserves a selection on another line" do
      state = selectable([{:lmx, "the important path"}])
      selected = picked(state, {1, 1}, {18, 1})
      assert selected.selection

      call = %{id: "bash-1", name: "bash", arguments: %{"command" => "mix test"}}

      result =
        Entry.new(:tool_result, %{
          "call_id" => "bash-1",
          "name" => "bash",
          "arguments" => call.arguments,
          "output" => "ok",
          "error" => false
        })

      # The announcement alone only appends, so the selection survives that.
      announced = info(selected, {:tool_call, call})
      assert announced.selection

      finished = info(announced, {:entry, result})
      assert finished.selection
      assert {:noreply, _} = release(finished, {18, 1})
      assert_receive {:copied, "the important path"}
      assert_receive {:copied, "the important path"}
    end

    test "a terminal with no clipboard says so rather than failing silently" do
      state =
        sized(
          tui(lines: [{:lmx, "a line"}], clipboard: fn _ -> {:error, :unsupported_transport} end)
        )

      told = picked(state, {1, 1}, {5, 1})

      refute told.selection

      assert Enum.any?(
               told.lines,
               &match?({:lmx, "this terminal transport has no clipboard" <> _}, &1)
             )
    end
  end

  describe "scrolling back" do
    # The frame is 24 high: 3 for the input, 1 for the status, 20 for the
    # transcript pane, of which 2 are its border. So 18 rows are visible.
    defp scrolling(n), do: sized(tui(lines: said(n)))

    test "shows the newest lines until somebody asks for older ones" do
      state = scrolling(100)

      assert screen(state) =~ "line 100"
      refute screen(state) =~ "line 50"
    end

    test "page up moves back by a screenful and page down returns" do
      state = scrolling(100) |> press("page_up")

      assert state.scroll > 0
      refute screen(state) =~ "line 100"
      assert screen(state) =~ "line 70"

      assert press(state, "page_down").scroll == 0
    end

    test "mouse wheel and Ctrl+Shift arrows scroll by a few rows" do
      state = scrolling(100)

      assert {:noreply, wheeled} =
               TUI.handle_event(%Mouse{kind: "scroll_up"}, state)

      assert wheeled.scroll == 3
      assert press(wheeled, "down", ["ctrl", "shift"]).scroll == 0
      assert press(state, "up", ["ctrl", "shift"]).scroll == 3
    end

    test "a wheel burst defers intermediate paints and flushes before another action" do
      state = sized(tui(lines: said(100), scroll_coalesce?: true))

      {:noreply, one, render?: false} =
        TUI.handle_event(%Mouse{kind: "scroll_up"}, state)

      {:noreply, two, render?: false} =
        TUI.handle_event(%Mouse{kind: "scroll_up"}, one)

      assert two.scroll == 6
      assert two.terminal.row_cache == nil

      # A click must observe the final wheel position even if its timer has
      # not fired. The bottom marker is centered on row 19.
      assert {:noreply, clicked} =
               TUI.handle_event(%Mouse{kind: "down", button: "left", x: 40, y: 19}, two)

      assert clicked.scroll == 0
      assert clicked.terminal.scroll_pending == nil
      assert clicked.terminal.row_cache
    end

    # The regression this is here for: paging measured the transcript with the
    # two-tuple default renderer while the pane drew it with the rich one, so
    # the first Page Up over a transcript containing a tool output row — which
    # is every real transcript — crashed the app outright.
    test "paging over every row the transcript actually stores" do
      lines =
        [
          {:you, "read the config"},
          {:tool_heading, "call_1", :read, "read", "config.yaml"},
          {:tool_detail, "call_1", :ordinary, "timeout_seconds: 30"},
          {:tool_output, "call_1", :first, :ok, "timeout_seconds: 30"},
          {:tool_output, "call_1", :rest, :ok, ""},
          {:tool_question, "call_2", "Which one?"},
          {:tool_option, "call_2", 1, "the first", "a description"},
          {:tool_answer, "call_2", "the first"},
          {:tool_code, "call_3", :add, []},
          {:subagent_child,
           %{
             id: "child_1",
             name: "holden-gretzky",
             kind: "explore",
             goal: "find the config",
             status: "running",
             activity: "read",
             count: 2,
             text: "read config.yaml"
           }},
          {:summary, "3 reqs · 1.2k tokens"},
          {:space, ""},
          {:model, "The default is 30 seconds."}
        ] ++ said(60)

      state = sized(tui(lines: lines))

      assert {:noreply, paged} = TUI.handle_event(key("page_up"), state)
      assert paged.scroll > 0
      assert is_binary(screen(paged))

      # And back down again, and past the beginning, without ever measuring a
      # row the pane would not draw.
      deep = Enum.reduce(1..12, state, fn _n, state -> press(state, "page_up") end)
      assert screen(deep) =~ "read the config"
      assert press(deep, "page_down").scroll < deep.scroll
    end

    test "paging past the beginning stops at it rather than scrolling into nothing" do
      state = scrolling(5)

      state = Enum.reduce(1..10, state, fn _n, state -> press(state, "page_up") end)

      assert screen(state) =~ "line 1"
      assert screen(state) =~ "line 5"
    end

    test "says how far back it is, because a still pane looks like a stopped agent" do
      scrolled = scrolling(100) |> press("page_up")
      [{%Paragraph{block: block}, _rect} | _] = TUI.render(scrolled, @frame)

      assert [%BlockTitle{content: title, alignment: :center, position: :bottom} | _] =
               block.titles

      assert title =~ "↓ #{scrolled.scroll} lines below · click for latest"
      assert hd(block.titles).style.fg == :yellow
      assert block.borders == [:top, :bottom]

      [{%Paragraph{block: bottom_block}, _rect} | _] = TUI.render(scrolling(100), @frame)
      assert bottom_block.borders == [:top]
      refute screen(scrolling(100)) =~ "lines below"
    end

    test "clicking the centered scrollback marker returns to the latest rows" do
      scrolled = scrolling(100) |> press("page_up")
      assert scrolled.scroll > 0

      latest = events(scrolled, [{"down", 40, 19}])
      assert latest.scroll == 0
      assert screen(latest) =~ "line 100"
    end

    test "typing and submitting keep scrollback in place" do
      session = fake_session(snapshot("01SESSION"))
      scrolled = sized(tui(session: session, lines: said(100))) |> press("page_up")
      typed = type(scrolled, "follow up")

      assert typed.scroll == scrolled.scroll
      sent = press(typed, "enter")
      assert_receive {:prompted, "follow up"}
      assert sent.scroll > 0
      assert screen(sent) =~ "click for latest"
    end

    test "a transcript at the bottom follows what arrives" do
      {:noreply, state} =
        TUI.handle_info({:lemieux, "01SESSION", {:text_delta, "new"}}, scrolling(100))

      assert state.scroll == 0
      assert screen(state) =~ "new"
    end

    test "a transcript scrolled back holds its place while the model talks" do
      state = scrolling(100) |> press("page_up")
      was = state.scroll

      {:noreply, state} =
        TUI.handle_info({:lemieux, "01SESSION", {:text_delta, "and more"}}, state)

      # The same text, still: rows arriving underneath a reader must not slide
      # what they are reading off the top.
      assert screen(state) =~ "line 67"
      assert screen(state) =~ "line 84"
      refute screen(state) =~ "and more"

      # And the distance to the bottom grew by the response row, which is what
      # holding the text still *means* when the offset is measured from the
      # bottom.
      assert state.scroll == was + 1
    end

    test "and returns to following once it is scrolled back to the bottom" do
      state = scrolling(100) |> press("page_up") |> press("page_down")

      {:noreply, state} =
        TUI.handle_info({:lemieux, "01SESSION", {:text_delta, "newest"}}, state)

      assert screen(state) =~ "newest"
    end

    test "row_cache survives Transcript.splice for untouched rows and clears on hydrate and clear" do
      kept_row = {:model, "untouched line"}
      removed_row = {:tool_output, "call_1", :first, :ok, "old preview"}
      new_row = {:tool_output, "call_1", :first, :ok, "new preview"}

      state =
        sized(tui(lines: [removed_row, kept_row]))
        |> put_in([Access.key!(:terminal), :row_cache], %{
          width: 78,
          theme: TUI.Theme.dark(),
          rows: %{removed_row => [:old_cached], kept_row => [:kept_cached]}
        })

      spliced = TUI.Transcript.splice(state, [], [removed_row], [new_row], [kept_row])
      assert spliced.terminal.row_cache.rows == %{kept_row => [:kept_cached]}

      cleared = TUI.Lifecycle.cleared(spliced)
      assert cleared.terminal.row_cache == nil

      session = fake_session(snapshot("01HYDRATE"))

      details = %{
        session: session,
        snapshot: snapshot("01HYDRATE"),
        models: [],
        providers: [],
        model_metadata: %{},
        efforts: [],
        mcp: []
      }

      hydrated =
        TUI.SessionHydration.hydrate(spliced, details, %{
          view: %{width: 78, theme: TUI.Theme.dark(), renderers: TUI.Renderer.builtin()},
          history_limit: 50,
          empty_tools: TUI.Setup.no_tools(nil),
          idle_turn: TUI.Turn.idle_turn()
        })

      assert hydrated.terminal.row_cache == nil
    end
  end
end
