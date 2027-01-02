defmodule Lemieux.TUI.QuestionFlowTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Frame
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.Paragraph
  alias ExRatatui.Widgets.Tabs
  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Tools.AskUser
  alias Lemieux.TUI
  alias Lemieux.TUI.QuestionPanel
  alias Lemieux.TUI.Screen
  alias Lemieux.TUI.Width
  alias LemieuxTest.SessionFixtures

  @frame %Frame{width: 80, height: 24}
  @moduletag :tmp_dir

  defp single do
    %{
      call_id: "ask-1",
      ask_user: true,
      question: "Which database?",
      options: [%{label: "Postgres", description: "Existing service"}, %{label: "SQLite"}]
    }
  end

  test "advancing after an edit restores the next answer, including its highlighted choice" do
    state =
      tui(session: fake_session(snapshot("01REVISIT"))) |> info({:question, questionnaire()})

    review = state |> press("enter") |> press("down") |> press("enter")
    region = review |> press("down") |> press("enter") |> press("enter")
    assert region.tools.question_flow.selected == 1
    assert screen(region) =~ "› ✓ West"
    region |> press("enter") |> press("enter")
    assert_receive {:answered, _, %{"answers" => [_, %{"selected" => ["west"]}]}}
  end

  test "Tab updates review and the response and never submits an invalidated answer" do
    payload = %{
      questionnaire()
      | questions: [%{question_id: "days", question: "Days?", type: "number"}]
    }

    state = tui(session: fake_session(snapshot("01EDIT"))) |> info({:question, payload})
    state = state |> type("2") |> press("enter") |> press("back_tab") |> type("x")
    invalid = press(state, "tab")
    assert invalid.tools.question_flow.review?
    refute Map.has_key?(invalid.tools.question_flow.answers, "days")
    retry = press(invalid, "enter")
    refute_received {:answered, _, _}
    assert typed(retry) == "2x"
    assert screen(press(retry, "enter")) =~ "Enter a number"
    review = retry |> press("backspace") |> type("5") |> press("tab")
    assert screen(review) =~ "    25"
    press(review, "enter")
    assert_receive {:answered, _, %{"answers" => [%{"number" => "25"}]}}
  end

  test "only a fresh press on a visible submission row can send an answer" do
    state = tui(session: fake_session(snapshot("01VISIBLE"))) |> info({:question, single()})
    review = press(state, "enter")
    assert {:noreply, ^review} = TUI.handle_event(%{key("enter") | kind: "repeat"}, review)
    tiny = put_in(review.terminal, %{review.terminal | width: 28, height: 8})
    assert screen_at(tiny, %Frame{width: 28, height: 8}) =~ "Enlarge"
    assert press(tiny, "enter").tools.question_flow.review?
    refute_received {:answered, _, _}
    press(review, "enter")
    assert_receive {:answered, _, "Postgres"}
  end

  test "a remapped submit key still requires a fresh press and a visible action" do
    state = tui(session: fake_session(snapshot("01KEYS"))) |> info({:question, questionnaire()})

    state =
      put_in(state.status.keys, TUI.Keys.from_map!(%{"ctrl-j" => "submit", "enter" => "forward"}))

    state = press(state, "enter")
    assert state.tools.question_flow.index == 0
    review = state |> press("j", ["ctrl"]) |> press("j", ["ctrl"])
    assert review.tools.question_flow.review?
    assert screen(review) =~ "ctrl-j confirm"
    assert {:noreply, ^review} = TUI.handle_event(%{key("j", ["ctrl"]) | kind: "repeat"}, review)
    compact = put_in(review.terminal, %{review.terminal | width: 38, height: 12})
    scrolled = press(compact, "page_up")
    refute screen_at(scrolled, %Frame{width: 38, height: 12}) =~ "Submit answers"
    restored = press(scrolled, "j", ["ctrl"])
    assert screen_at(restored, %Frame{width: 38, height: 12}) =~ "Submit answers"
    refute_received {:answered, _, _}
    press(restored, "j", ["ctrl"])
    assert_receive {:answered, _, %{"answers" => [_, _]}}
  end

  test "tabbing out of an option note saves it without skipping a step" do
    state = tui(session: fake_session(snapshot("01NOTE"))) |> info({:question, questionnaire()})
    second = state |> press("n") |> type("prefer") |> press("tab")
    assert second.tools.question_flow.index == 1

    review =
      second |> press("back_tab") |> press("n") |> type(" this") |> press("tab") |> press("enter")

    assert screen(review) =~ "prefer this"
    press(review, "enter")

    assert_receive {:answered, _,
                    %{"answers" => [%{"option_notes" => %{"pg" => "prefer this"}}, _]}}
  end

  test "closing a question restores the composer's original insertion point" do
    state = tui(session: fake_session(snapshot("01CURSOR"))) |> type("ac") |> press("left")
    answer = state |> info({:question, single()}) |> press("esc")
    assert typed(type(answer, "b")) == "abc"
  end

  test "questions, focus and supporting text have distinct colours on dark and light pages" do
    for name <- ["dark", "light"] do
      state = tui(theme: name) |> info({:question, single()})
      theme = Screen.theme(state)
      cells = painted_cells(state)
      assert label_cell(cells, "Which database?").fg == theme.voices.question
      assert label_cell(cells, "Postgres").fg == theme.accent
      assert label_cell(cells, "Existing service").fg == theme.text.muted
      assert label_cell(cells, "Ctrl+Shift+C").fg == theme.text.muted
    end
  end

  test "a green accent keeps the completed and active tabs distinct on returning to an answer" do
    state = tui() |> command("/color green") |> info({:question, questionnaire()})
    state = press(state, "enter")
    cells = painted_cells(state)
    assert label_cell(cells, "1 ✓").fg == :yellow
    assert label_cell(cells, "2 ·").fg == :green
    assert label_cell(painted_cells(press(state, "back_tab")), "1 ✓").fg == :green
  end

  defp answer_cursor(state) do
    {editor, area} =
      Enum.find(TUI.render(state, @frame), fn
        {%ExRatatui.Widgets.Textarea{block: %{title: title}}, _area} ->
          title =~ "saves"

        _other ->
          false
      end)

    widget_cells([{editor, area}])
    |> Enum.filter(
      &(&1.row == area.y + 1 and &1.col > area.x and &1.col < area.x + area.width - 1 and
          (&1.bg != :reset or :reversed in &1.modifiers))
    )
  end

  test "answer cursors paint the insertion cell in every theme, including after wrapping" do
    payload = %{
      questionnaire()
      | questions: [%{question_id: "why", question: "Why?", type: "text", options: []}]
    }

    for theme <- ["dark", "light", "mono"] do
      state = tui(theme: theme) |> info({:question, payload})
      assert [empty] = answer_cursor(state)
      assert empty.symbol == " "

      state = state |> type("abc") |> press("left")
      assert [middle] = answer_cursor(state)
      assert middle.symbol == "c"
      assert middle.col == empty.col + 2

      padding = String.duplicate("word ", 50)
      state = type(state, padding)
      assert typed(state) == "ab" <> padding <> "c"
      assert [%{symbol: "c"}] = answer_cursor(state)
      hidden = put_in(state.terminal.cursor_blink.visible?, false)
      assert answer_cursor(hidden) == []
      assert [_revealed] = answer_cursor(press(hidden, "home"))
    end
  end

  test "Other and note editors paint a cursor and restore drafts across question tabs" do
    state =
      tui()
      |> info({:question, questionnaire()})
      |> press("down")
      |> press("down")
      |> press("enter")

    assert [_empty] = answer_cursor(state)
    state = type(state, "custom") |> press("tab") |> press("back_tab")
    assert typed(state) == "custom"
    assert [_restored] = answer_cursor(state)

    # A note editor uses the same footer as a free-form answer.
    note = tui() |> info({:question, questionnaire()}) |> press("n")
    assert [_note] = answer_cursor(note)
  end

  test "long labels and descriptions wrap completely and remain scrollable" do
    label = "Choose the existing database with all its historical records preserved"

    description =
      String.duplicate("Consider the migration consequences carefully. ", 12) <> "TAIL_SENTINEL"

    payload = %{
      call_id: "long",
      ask_user: true,
      question: "Choose?",
      options: [%{label: label, description: description}, %{label: "Second choice"}]
    }

    state = tui() |> info({:question, payload})
    frame = %Frame{width: 44, height: 24}

    assert {:noreply, state} =
             TUI.handle_event(%ExRatatui.Event.Resize{width: 44, height: 24}, state)

    widgets = TUI.render(state, frame)

    {body, _} =
      Enum.find(widgets, fn
        {%Paragraph{text: rows}, _} when is_list(rows) ->
          Enum.any?(rows, fn row ->
            Enum.any?(row.spans, &String.starts_with?(&1.content, "›"))
          end)

        _ ->
          false
      end)

    rows = Enum.map(body.text, fn row -> Enum.map_join(row.spans, & &1.content) end)
    assert Enum.any?(rows, &String.contains?(&1, "TAIL_SENTINEL"))
    assert Enum.all?(rows, &(Width.of(&1) <= 40))
    assert length(rows) > 20
    state = Enum.reduce(1..30, state, fn _, state -> press(state, "page_down") end)
    assert screen_at(state, frame) =~ "TAIL_SENTINEL"
    scrolled_back = press(state, "page_up")
    assert scrolled_back.tools.question_flow.body_scroll < state.tools.question_flow.body_scroll
    state = press(state, "down")
    assert screen_at(state, frame) =~ "Second choice"
    assert state.tools.question_flow.selected == 1
  end

  defp question_view(state, region \\ :body),
    do:
      QuestionPanel.selection_views(
        state.tools.question_flow,
        Screen.panes(state)
      )[region]

  defp mouse(state, kind, x, y), do: events(state, [{kind, x, y}])

  test "question text copies across soft wraps without changing the answer or draft" do
    value = "https://example.test/" <> String.duplicate("abcdef", 12)

    state =
      tui(clipboard: copying())
      |> info({:question, %{single() | question: value}})

    assert {:noreply, state} =
             TUI.handle_event(%ExRatatui.Event.Resize{width: 44, height: 24}, state)

    before = state.tools.question_flow
    view = question_view(state)
    rows = Enum.take_while(view.meta, &(&1.text != ""))
    state = mouse(state, "down", view.area.x, view.area.y - view.scroll)

    state =
      mouse(
        state,
        "drag",
        view.area.x + view.area.width - 1,
        view.area.y + length(rows) - 1 - view.scroll
      )

    state = mouse(state, "up", view.area.x, view.area.y)
    assert_receive {:copied, ^value}
    assert Map.drop(state.tools.question_flow, [:selection]) == before
    assert typed(state) == ""
    assert screen_at(state, %Frame{width: 44, height: 24}) =~ "https://example.test/"
  end

  test "a scrolled option description copies without markers and preserves a note draft" do
    description = String.duplicate("examine the consequences carefully ", 10) |> String.trim()

    payload = %{
      single()
      | options: [%{label: "First", description: description}, %{label: "Second"}]
    }

    state =
      tui(clipboard: copying())
      |> info({:question, payload})

    state = state |> press("n") |> type("keep this note")
    before = state.tools.question_flow
    view = question_view(state)
    index = Enum.find_index(view.meta, &String.contains?(&1.text, "First"))
    # Start on the option, then scroll while dragging to the final continuation.
    state = mouse(state, "down", view.area.x, view.area.y + index - view.scroll)
    state = Enum.reduce(1..30, state, fn _, acc -> press(acc, "page_down") end)
    view = question_view(state)
    last = Enum.find_index(view.meta, &String.contains?(&1.text, "Second")) - 1

    state =
      mouse(state, "drag", view.area.x + view.area.width - 1, view.area.y + last - view.scroll)

    state = mouse(state, "up", view.area.x, view.area.y)
    assert_receive {:copied, copied}
    assert copied == "First — " <> description
    assert typed(state) == "keep this note"
    assert state.tools.question_flow.selected == before.selected
    assert state.tools.question_flow.note_option == before.note_option
  end

  test "preview mouse selection respects the side panel borders and wide characters" do
    payload = %{single() | options: [%{label: "First", preview: "界界 sample"}]}

    state =
      tui(clipboard: copying())
      |> info({:question, payload})

    view = question_view(state, :visual)
    row = Enum.find_index(view.meta, &String.contains?(&1.text, "sample"))
    state = mouse(state, "down", view.area.x, view.area.y + row - view.scroll)
    state = mouse(state, "drag", view.area.x + 12, view.area.y + row - view.scroll)
    state = mouse(state, "up", view.area.x, view.area.y)
    assert_receive {:copied, "界界 sample"}
    assert state.tools.question_flow.selected == 0
  end

  test "transcript selection remains available above an open question" do
    state =
      tui(
        lines: [{:lmx, "transcript value"}],
        clipboard: copying()
      )
      |> info({:question, single()})

    pane = Screen.transcript_pane(state)
    state = mouse(state, "down", pane.x + 1, pane.y + 1)
    state = mouse(state, "drag", pane.x + 30, pane.y + 1)
    state = mouse(state, "up", pane.x + 30, pane.y + 1)
    assert_receive {:copied, text}
    assert text =~ "transcript value"
    assert state.tools.question_flow.call_id == "ask-1"
  end

  test "resizing between inline and side previews invalidates old selection coordinates" do
    payload = %{single() | options: [%{label: "First", preview: "sample value"}]}

    state =
      tui(clipboard: copying())
      |> info({:question, payload})

    assert {:noreply, state} =
             TUI.handle_event(%ExRatatui.Event.Resize{width: 53, height: 24}, state)

    view = question_view(state)
    state = mouse(state, "down", view.area.x, view.area.y)
    state = mouse(state, "drag", view.area.x + 4, view.area.y)

    assert {:noreply, state} =
             TUI.handle_event(%ExRatatui.Event.Resize{width: 104, height: 24}, state)

    expected = QuestionPanel.copy_text(state.tools.question_flow)
    _state = press(state, "c", ["ctrl", "shift"])
    assert_receive {:copied, ^expected}
  end

  test "keyboard copy includes previews and preserves an open question" do
    payload = %{single() | options: [%{label: "First", preview: "sample value"}]}

    state =
      tui(clipboard: copying())
      |> info({:question, payload})

    flow = state.tools.question_flow
    state = press(state, "c", ["ctrl", "shift"])
    assert_receive {:copied, copied}
    assert copied =~ "Which database?"
    assert copied =~ "sample value"
    assert state.tools.question_flow == flow
    assert typed(state) == ""
  end

  test "single question takes over the input and waits for explicit review submission" do
    state = tui(session: fake_session(snapshot("01SESSION"))) |> type("unsent draft")
    state = info(state, {:question, single()})

    assert state.tools.question_flow
    assert typed(state) == ""
    assert screen(state) =~ "Which database?"
    assert screen(state) =~ "Other · type your own answer"
    assert Enum.any?(TUI.render(state, @frame), fn {widget, _rect} -> match?(%Tabs{}, widget) end)

    state = state |> press("down") |> press("enter")
    assert state.tools.question_flow.review?
    assert screen(state) =~ "SQLite"
    refute_received {:answered, "ask-1", _answer}

    state = press(state, "enter")
    assert_receive {:answered, "ask-1", "SQLite"}
    assert state.tools.question_flow == nil
    assert typed(state) == "unsent draft"
  end

  test "batch advances through tabs, accepts Other, and allows editing before submission" do
    state =
      tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, questionnaire()})

    state = press(state, "enter")
    assert screen(state) =~ "Which region?"

    state = state |> press("down") |> press("down") |> press("enter")
    assert state.tools.question_flow.other?
    state = state |> type("Central") |> press("enter")
    assert state.tools.question_flow.review?
    assert screen(state) =~ "Central"
    refute_received {:answered, "ask-2", _answer}

    state = state |> press("up") |> press("enter")
    editing = screen(state)
    assert editing =~ "Which region?"
    assert editing =~ "East"
    assert editing =~ "West"
    refute editing =~ "Review your answers"
    state = state |> press("up") |> press("enter")
    assert state.tools.question_flow.review?
    assert screen(state) =~ "West"
    _state = press(state, "enter")

    assert_receive {:answered, "ask-2",
                    %{"answers" => [%{"selected" => ["pg"]}, %{"selected" => ["west"]}]}}
  end

  test "Tab cycles questions while arrows edit a typed Other draft" do
    state =
      tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, questionnaire()})

    state = state |> press("down") |> press("down") |> press("enter") |> type("Centrl")
    state = state |> press("left") |> type("a")
    assert typed(state) == "Central"
    state = press(state, "tab")
    assert state.tools.question_flow.index == 1
    state = state |> press("right") |> press("right")
    assert state.tools.question_flow.index == 0
    assert state.tools.question_flow.other?
    assert typed(state) == "Central"
    assert screen(state) =~ "Central"
    state = press(state, "back_tab")
    assert state.tools.question_flow.review?
  end

  test "a suggestion accepts a note and sends it with its selected option" do
    state =
      tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, questionnaire()})

    state = state |> press("n") |> type("Keep the existing service") |> press("enter")
    assert state.tools.question_flow.index == 1

    assert get_in(state.tools.question_flow.answers, ["database", "option_notes", "pg"]) ==
             "Keep the existing service"

    _state = state |> press("enter") |> press("enter")

    assert_receive {:answered, "ask-2",
                    %{"answers" => [%{"selected" => ["pg"], "option_notes" => notes}, _]}}

    assert notes == %{"pg" => "Keep the existing service"}
  end

  test "Escape leaves note editing without cancelling the question panel" do
    state =
      tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, questionnaire()})

    state = state |> press("n") |> type("Keep this path") |> press("esc")

    assert state.tools.question_flow.note_option == nil
    refute_received :cancelled
    assert typed(state) == ""

    state = press(state, "n")
    assert typed(state) == "Keep this path"
    state = state |> press("esc") |> press("esc")
    assert state.tools.question_flow == nil
    assert_receive :cancelled
  end

  test "a single question sends the suggested answer together with its note" do
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, single()})
    state = state |> press("n") |> type("Only for local development") |> press("enter")
    assert state.tools.question_flow.review?
    assert screen(state) =~ "Postgres"
    assert screen(state) =~ "Only for local development"
    _state = press(state, "enter")
    assert_receive {:answered, "ask-1", "Postgres | Note: Only for local development"}
  end

  test "Escape and Ctrl-C close the whole questionnaire and restore the draft" do
    for key <- [{"esc", []}, {"c", ["ctrl"]}] do
      state = tui(session: fake_session(snapshot("01SESSION"))) |> type("unsent draft")
      state = info(state, {:question, questionnaire()})
      {code, modifiers} = key

      state =
        if code == "esc",
          do: state |> press("right") |> press("right"),
          else: state |> press("down") |> press("down") |> press("enter") |> type("Central")

      state = press(state, code, modifiers)
      assert state.tools.question_flow == nil
      assert typed(state) == "unsent draft"
      assert_receive :cancelled
    end
  end

  test "multiple selection toggles choices and Other accepts spaces" do
    [first, second] = questionnaire().questions
    first = %{first | multiple: true}
    question = %{questionnaire() | questions: [first, second]}
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, question})

    state = state |> press(" ") |> press("down") |> press(" ") |> press("enter")
    assert get_in(state.tools.question_flow.answers, ["database", "selected"]) == ["pg", "sqlite"]
    assert screen(state) =~ "Which region?"

    state = state |> press("down") |> press("down") |> press("enter")
    _state = state |> type("US Central") |> press("enter") |> press("enter")

    assert_receive {:answered, "ask-2",
                    %{
                      "answers" => [
                        %{"selected" => ["pg", "sqlite"]},
                        %{"text" => "US Central"}
                      ]
                    }}
  end

  test "checkbox questions show checked state and submit all selected ids" do
    [first, second] = questionnaire().questions
    question = %{questionnaire() | questions: [Map.put(first, :type, "multi_select"), second]}
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, question})

    assert screen(state) =~ "[ ] Postgres"
    state = state |> press(" ") |> press("down") |> press(" ")
    assert screen(state) =~ "[x] Postgres"
    assert screen(state) =~ "[x] SQLite"
    _state = state |> press("enter") |> press("enter") |> press("enter")
    assert_receive {:answered, "ask-2", %{"answers" => [%{"selected" => ["pg", "sqlite"]}, _]}}
  end

  test "ranking requires every priority, preserves it across tabs, and sends ordered ids" do
    [first, second] = questionnaire().questions
    question = %{questionnaire() | questions: [Map.put(first, :type, "ranking"), second]}
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, question})

    state = state |> press("2") |> press("enter")
    assert state.tools.question_flow.index == 0
    assert screen(state) =~ "[2] Postgres"

    state = state |> press("down") |> press("1") |> press("right") |> press("left")
    assert screen(state) =~ "[1] SQLite"
    assert get_in(state.tools.question_flow.answers, ["database", "ranked"]) == ["sqlite", "pg"]

    state = state |> press("enter") |> press("enter")
    assert state.tools.question_flow.review?
    assert screen(state) =~ "1. SQLite, 2. Postgres"
    _state = press(state, "enter")
    assert_receive {:answered, "ask-2", %{"answers" => [%{"ranked" => ["sqlite", "pg"]}, _]}}
  end

  test "ranking has no Other choice and wraps directly between ranked items" do
    [first, second] = questionnaire().questions
    question = %{questionnaire() | questions: [Map.put(first, :type, "ranking"), second]}
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, question})

    refute screen(state) =~ "Other · type your own answer"
    state = state |> press("down") |> press("down")
    assert state.tools.question_flow.selected == 0
    assert state.tools.question_flow.other? == false
  end

  defp panel_area(widgets) do
    Enum.find_value(widgets, fn
      {%Block{title: " ask_user · review before sending "}, area} -> area
      _other -> nil
    end)
  end

  test "the panel stays one height and the transcript ends at its top" do
    [first, second] = questionnaire().questions
    first = Map.put(first, :diagram, "long diagram\nsecond line\nthird line")
    payload = %{questionnaire() | questions: [first, second]}

    state =
      tui(session: fake_session(snapshot("01SESSION")), lines: [{:model, "latest answer"}])
      |> info({:question, payload})

    widgets = TUI.render(state, @frame)
    {transcript, transcript_area} = hd(widgets)
    assert inspect(transcript.text) =~ "latest answer"

    first_area = panel_area(widgets)
    assert transcript_area.y + transcript_area.height == first_area.y

    second = press(state, "right")
    review = press(second, "right")
    assert second.tools.question_flow.index == 1
    assert review.tools.question_flow.review?
    assert panel_area(TUI.render(second, @frame)) == first_area
    assert panel_area(TUI.render(review, @frame)) == first_area
  end

  test "ranking notes remain visible in review and apply to the whole question" do
    [first, second] = questionnaire().questions
    question = %{questionnaire() | questions: [Map.put(first, :type, "ranking"), second]}
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, question})
    state = state |> press("n") |> type("Low migration risk") |> press("enter")
    state = state |> press("2") |> press("down") |> press("1") |> press("enter")
    state = state |> press("enter")
    assert state.tools.question_flow.review?
    assert screen(state) =~ "note: Low migration risk"
    _state = press(state, "enter")

    assert_receive {:answered, "ask-2",
                    %{
                      "answers" => [
                        %{"ranked" => ["sqlite", "pg"], "notes" => "Low migration risk"},
                        _
                      ]
                    }}
  end

  test "free text and numeric questions use the editor and retain drafts across tabs" do
    payload = %{
      questionnaire()
      | questions: [
          %{question_id: "reason", question: "Why?", type: "text", options: []},
          %{question_id: "days", question: "How many days?", type: "number", options: []}
        ]
    }

    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, payload})
    assert screen(state) =~ "Type your answer below"
    state = state |> type("Because it helps") |> press("right") |> press("left")
    state = press(state, "tab")
    assert state.tools.question_flow.index == 1
    state = press(state, "back_tab")
    assert typed(state) == "Because it helps"

    state = state |> press("enter") |> type("soon") |> press("enter")
    assert state.tools.question_flow.index == 1
    state = press(state, "back_tab")
    assert state.tools.question_flow.index == 0
    state = press(state, "tab")
    assert typed(state) == "soon"

    state =
      state
      |> press("backspace")
      |> press("backspace")
      |> press("backspace")
      |> press("backspace")

    state = state |> type("2.5") |> press("enter")
    assert state.tools.question_flow.review?
    _state = press(state, "enter")

    assert_receive {:answered, "ask-2",
                    %{"answers" => [%{"text" => "Because it helps"}, %{"number" => "2.5"}]}}
  end

  test "a multi-select note applies to the whole question without choosing an option" do
    [first, second] = questionnaire().questions
    question = %{questionnaire() | questions: [%{first | multiple: true}, second]}
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, question})
    state = state |> press("n") |> type("Keep the migration path") |> press("enter")
    assert state.tools.question_flow.index == 0
    assert get_in(state.tools.question_flow.answers, ["database"]) == nil
    state = state |> press("down") |> press(" ") |> press("enter") |> press("enter")
    assert state.tools.question_flow.review?
    assert screen(state) =~ "note: Keep the migration path"
    _state = press(state, "enter")

    assert_receive {:answered, "ask-2",
                    %{
                      "answers" => [
                        %{"selected" => ["sqlite"], "notes" => "Keep the migration path"},
                        %{"selected" => ["east"]}
                      ]
                    }}
  end

  test "Escape leaves a question-wide note draft available for later editing" do
    [first, second] = questionnaire().questions
    question = %{questionnaire() | questions: [Map.put(first, :type, "multi_select"), second]}
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, question})

    state = state |> press("n") |> type("Keep migration small") |> press("esc")
    assert state.tools.question_flow.note_option == nil
    refute_received :cancelled

    state = press(state, "n")
    assert typed(state) == "Keep migration small"
  end

  test "a diagram keeps its spacing and leaves the choices visible across tabs" do
    diagram = "  source ──▶ cache\n              │\n              ▼\n           provider"
    [first, second] = questionnaire().questions
    first = Map.put(first, :diagram, diagram)
    question = %{questionnaire() | questions: [first, second]}
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, question})

    widgets = TUI.render(state, @frame)
    painted = Enum.map_join(widget_cells(widgets), & &1.symbol)
    assert painted =~ "  source ──▶ cache"
    assert painted =~ "              │"
    assert painted =~ "Other · type your own answer"

    panel_area = panel_area(widgets)

    other_tab = press(state, "tab")
    assert other_tab.tools.question_flow.index == 1

    other_area = panel_area(TUI.render(other_tab, @frame))

    assert other_area.height <= panel_area.height
  end

  test "each suggestion shows its own diagram to the right of the question" do
    [first, second] = questionnaire().questions
    [postgres, sqlite] = first.options
    postgres = Map.put(postgres, :diagram, "request → Postgres")
    sqlite = Map.put(sqlite, :diagram, "request → SQLite")
    question = %{questionnaire() | questions: [%{first | options: [postgres, sqlite]}, second]}
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, question})

    widgets = TUI.render(state, @frame)

    {_body, body_area} =
      Enum.find(widgets, fn
        {%Paragraph{text: lines, block: nil}, _area} when is_list(lines) ->
          Enum.any?(lines, &(inspect(&1) =~ "Which database?"))

        _other ->
          false
      end)

    assert {%Paragraph{block: %Block{title: " Example · Postgres "}}, side_area} =
             Enum.find(widgets, fn
               {%Paragraph{block: %Block{title: " Example · Postgres "}}, _area} -> true
               _other -> false
             end)

    assert side_area.x > body_area.x
    assert screen(state) =~ "request → Postgres"
    state = press(state, "down")
    assert screen(state) =~ "request → SQLite"
    refute screen(state) =~ "request → Postgres"
  end

  test "a mouse click on Review handles a multiline question" do
    review = review_text("Why?\nGive details.", "First")
    assert screen(review) =~ "Why? Give details."
    _state = press(review, "enter")
    assert_receive {:answered, "ask-2", %{"answers" => [%{"text" => "First"}]}}
  end

  test "Review shows a one-line answer but submits every line after a mouse click" do
    review = review_text("Why?", "First\nSecond")
    assert screen(review) =~ "First Second"
    _state = press(review, "enter")
    assert_receive {:answered, "ask-2", %{"answers" => [%{"text" => "First\nSecond"}]}}
  end

  defp review_text(prompt, answer) do
    question = %{question_id: "reason", question: prompt, type: "text", options: []}
    payload = %{questionnaire() | questions: [question]}
    state = tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, payload})
    [first | rest] = String.split(answer, "\n")
    state = Enum.reduce(rest, type(state, first), &type(press(&2, "enter", ["shift"]), &1))
    assert typed(state) == answer
    review = press(state, "enter")
    assert review.tools.question_flow.review?
    view = question_view(review)
    x = view.area.x + 4
    y = view.area.y + 2 - view.scroll
    pressed = mouse(review, "down", x, y)
    assert pressed.tools.question_flow.selection.region == :body
    mouse(pressed, "up", x, y)
  end

  test "review answers have indented colored rows and the answer box follows the choices" do
    state =
      tui(session: fake_session(snapshot("01SESSION"))) |> info({:question, questionnaire()})

    state = state |> press("enter") |> press("enter")
    widgets = TUI.render(state, @frame)

    {%Paragraph{text: lines}, body_area} =
      Enum.find(widgets, fn
        {%Paragraph{text: [first | _]}, _area} -> inspect(first) =~ "Review your answers"
        _other -> false
      end)

    text = Enum.map(lines, fn line -> line.spans |> Enum.map_join(& &1.content) end)

    assert Enum.find_index(text, &String.contains?(&1, "1. Which database?")) + 1 ==
             Enum.find_index(text, &String.contains?(&1, "    Postgres"))

    assert Enum.find_index(text, &String.contains?(&1, "2. Which region?")) + 1 ==
             Enum.find_index(text, &String.contains?(&1, "    East"))

    answer_line = Enum.find(lines, fn line -> hd(line.spans).content =~ "    Postgres" end)
    assert hd(answer_line.spans).style.fg == :green

    {_, footer_area} =
      Enum.find(widgets, fn
        {%Paragraph{block: %Block{title: " Answer "}}, _area} -> true
        _other -> false
      end)

    assert footer_area.y - (body_area.y + body_area.height) == 1
  end

  test "reattaching restores the panel, and an external resolution dismisses it" do
    question = single()
    pending = [%{call_id: "ask-1", kind: :question, payload: question}]
    state = mount_pending("02WAITING", pending)

    assert state.tools.question_flow
    assert screen(state) =~ "Which database?"

    entry =
      Entry.new(:tool_result, %{"call_id" => "ask-1", "name" => "ask_user", "output" => "SQLite"})

    state = info(state, {:entry, entry})
    assert state.tools.question_flow == nil
  end

  test "a real parked batch waits for TUI review before the provider receives answers", ctx do
    questions = [
      %{
        "id" => "database",
        "question" => "Which database?",
        "options" => [
          %{"id" => "pg", "label" => "Postgres"},
          %{"id" => "sqlite", "label" => "SQLite"}
        ]
      },
      %{
        "id" => "region",
        "question" => "Which region?",
        "options" => [%{"id" => "east", "label" => "East"}, %{"id" => "west", "label" => "West"}]
      }
    ]

    script = [
      Scripted.tool_call("ask-3", "ask_user", %{"questions" => questions}),
      Scripted.complete("received")
    ]

    {session, provider} =
      SessionFixtures.start_session(SessionFixtures.runtime(ctx), script, tools: [AskUser])

    id = SessionFixtures.begin_turn(session, "Ask me")

    assert_receive {:lemieux, ^id, {:question, payload}}
    assert payload.call_id == "ask-3"
    assert length(Scripted.requests(provider)) == 1

    state = tui(session: session, id: id) |> info({:question, payload})
    state = state |> press("enter") |> press("down") |> press("enter")
    assert state.tools.question_flow.review?
    assert length(Scripted.requests(provider)) == 1

    _state = press(state, "enter")
    assert_receive {:lemieux, ^id, {:finished, :stop}}

    payload = SessionFixtures.tool_result(provider)

    assert payload["structured_content"]["answers"] == [
             %{
               "question_id" => "database",
               "status" => "answered",
               "kind" => "selection",
               "selected" => ["pg"]
             },
             %{
               "question_id" => "region",
               "status" => "answered",
               "kind" => "selection",
               "selected" => ["west"]
             }
           ]
  end
end
