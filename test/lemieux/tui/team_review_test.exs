defmodule Lemieux.TUI.TeamReviewTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.{Mouse, Paste}
  alias ExRatatui.Frame
  alias Lemieux.CLI.TeamPlan
  alias Lemieux.TUI
  alias Lemieux.TUI.{History, Modal, Screen, TeamReview}

  defp state(summary \\ "Check warm cache hits") do
    spec = %{
      mode: "swarm",
      goal: "Find slow queries",
      success: "Report cold and warm p99",
      constraints: "Use a local checkout",
      lead: "test:model",
      member: "test:worker"
    }

    review = %{spec: spec, revision: 7, summary: summary, note: "Check instrumentation"}
    state = tui(session: self())
    put_in(state.session_view.team_review, review)
  end

  defp click(state, label) do
    {_, rect} =
      Enum.find(Modal.render(state, Screen.panes(state)), fn
        {%ExRatatui.Widgets.Paragraph{text: text}, _} when is_binary(text) -> text =~ label
        _ -> false
      end)

    assert rect.height > 0
    event = %Mouse{kind: "down", button: "left", x: rect.x, y: rect.y}
    assert {:noreply, state} = TUI.handle_event(event, state)
    state
  end

  test "team review distinguishes actions and warnings and keeps emphasis in mono" do
    review = TeamReview.restore(state())
    cells = painted_cells(review)
    assert label_cell(cells, "Done when").fg == :yellow
    assert label_cell(cells, "Read-only until").fg == :gray
    assert label_cell(cells, "[a Approve").fg == :green
    assert label_cell(cells, "[r Request").fg == :cyan
    confirm = press(review, "a")
    assert label_cell(painted_cells(confirm), "Start work").fg == :yellow

    mono = put_in(confirm.appearance.theme, TUI.Theme.mono())
    cells = widget_cells(Modal.render(mono, Screen.panes(mono)))
    assert Enum.all?(cells, &(&1.fg == :reset and &1.bg == :reset))
    assert :bold in label_cell(cells, "Start work").modifiers
    assert :bold in label_cell(cells, "[Enter Approve").modifiers
  end

  test "a late draft cannot take over a partially typed chat message" do
    state = state() |> type("a draft") |> TeamReview.restore()
    assert state.modal == nil
    assert typed(state) == "a draft"
    review = press(state, "f5")
    assert review.modal.stage == :review
    assert screen(review) =~ "Find slow queries"
    assert typed(press(review, "esc")) == "a draft"
  end

  test "a resumed review distinguishes original efforts from live defaults" do
    state = state()
    state = put_in(state.session_view.team_review.spec[:lead_effort], "medium")
    state = put_in(state.session_view.team_review.spec[:member_effort], "high")
    text = screen(TeamReview.restore(state))
    assert text =~ "Lead effort changed from medium to default"
    assert text =~ "Member effort changed from high to role defaults"
    refute text =~ "test:worker · high"
  end

  test "click and keyboard review require an explicit confirmation on a visible plan" do
    state = TeamReview.restore(state())
    assert screen(state) =~ "Report cold and warm p99"
    assert screen(state) =~ "Check instrumentation"
    assert press(state, "enter").modal.stage == :review
    confirm = click(state, "Approve")
    assert confirm.modal.stage == :confirm
    assert screen(confirm) =~ "Approve & run"
    assert press(confirm, "b").modal.stage == :review
    assert click(confirm, "Esc Back").modal.stage == :review
    hidden = put_in(confirm.terminal.width, 26)
    assert screen_at(hidden, %Frame{width: 26, height: 12}) =~ "Enlarge"
    blocked = press(hidden, "enter")
    assert blocked.modal.stage == :confirm
    assert blocked.modal.notice =~ "terminal size"
    assert press(blocked, "esc").modal.stage == :review
  end

  test "a host can still decline approval or feedback after the review opened" do
    state = TeamReview.restore(state())

    policy = fn
      {:plan, "approve"} -> {:deny, "Approval is locked"}
      {:plan, "edit " <> _} -> {:deny, "Editing is locked"}
      _ -> :allow
    end

    state = put_in(state.tool_choices.command_policy, policy)
    confirm = state |> press("a") |> press("enter")
    assert confirm.modal.stage == :confirm
    assert screen(confirm) =~ "Approval is locked"
    feedback = state |> press("r") |> type("Include cold starts") |> press("enter")
    assert feedback.modal.stage == :revise
    assert screen(feedback) =~ "Editing is locked"
  end

  test "a blank plan only offers revision, with bounded multiline feedback" do
    state = TeamReview.restore(state(""))
    assert press(state, "a").modal.stage == :review
    refute screen(state) =~ "Approve…"
    revise = click(state, "Request changes")
    assert press(revise, "enter").modal.notice =~ "Tell the lead"
    assert {:noreply, revise} = TUI.handle_event(%Paste{content: "add\r\nsmoke tests"}, revise)
    assert ExRatatui.textarea_get_value(revise.modal.editor) == "add\nsmoke tests"
    large = String.duplicate("x", TeamPlan.limit(:feedback))
    assert {:noreply, revise} = TUI.handle_event(%Paste{content: large}, revise)
    assert press(revise, "enter").modal.notice =~ "exceeds"
    assert revise |> press("esc") |> press("esc") |> Map.fetch!(:modal) == nil
  end

  test "narrow screens show both choices and scroll through the final assignment" do
    tasks = Enum.map_join(1..50, "\n", &"Review query #{&1}")
    state = state(tasks) |> TeamReview.restore()
    frame = %Frame{width: 38, height: 12}
    state = %{state | terminal: %{state.terminal | width: frame.width, height: frame.height}}
    top = screen_at(state, frame)
    assert top =~ "Approve"
    assert top =~ "Revise"
    assert top =~ "Esc"
    refute top =~ "Review query 50"
    scrolled = press(state, "end")
    assert screen_at(scrolled, frame) =~ "Review query 50"
    assert press(scrolled, "home").modal.offset == 0
    confirm = screen_at(press(scrolled, "a"), frame)
    assert confirm =~ "[Enter"
    assert confirm =~ "Esc Back"
  end

  test "session and refresh tokens isolate replies from a previous plan" do
    state = state()
    stale = make_ref()

    for reply <- [
          :open,
          :restore,
          {:revision_prompt, "ignore"},
          {:decision, :confirm, {:ok, "go"}}
        ] do
      assert {:noreply, ^state} = TeamReview.answer(state, stale, reply)
    end

    pending = put_in(state.session_view.team_review, %{pending: make_ref()})
    message = {:draft, stale, :complete, state.session_view.team_review}
    assert {:noreply, ^pending} = TeamReview.answer(pending, self(), message)
  end

  test "resumed plans wait until trust and first run prompts are both answered" do
    state = state() |> History.hold(:trust) |> History.hold(:first_run)
    assert TeamReview.restore(state).modal == nil
    held = History.answered(state, :first_run)
    assert History.held?(held.history)
    refute_received {:team_review, _, _}
    ready = History.answered(held, :trust)
    assert_received {:team_review, session, :restore}
    assert {:noreply, opened} = TeamReview.answer(ready, session, :restore)
    assert opened.modal.review.revision == 7
  end
end
