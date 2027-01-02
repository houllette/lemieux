defmodule Lemieux.TUI.FeedbackWizardTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.{Mouse, Paste, Resize}
  alias ExRatatui.Frame
  alias Lemieux.{Diagnostic, Entry, TUI}
  alias Lemieux.Feedback.Store
  alias Lemieux.Feedback.Store.JSONL

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    parent = self()
    ledger = JSONL.new(Path.join(tmp, "ledger"))
    issue = Diagnostic.new("tool", "tool error", {RuntimeError.exception("oops"), []})
    user = Entry.new(:user, %{"text" => "Please format the code"}, seq: 1)
    error = Entry.new(:error, %{"reason" => "formatting failed", "diagnostic" => issue}, seq: 2)

    summary =
      Entry.new(
        :extension_state,
        %{
          "namespace" => "lemieux.errors",
          "value" => %{"count" => 1, "error_ids" => [issue["id"]]}
        },
        seq: 3
      )

    session = fake_session(snapshot("example", [user, error, summary]))

    submit = fn body ->
      send(parent, {:submitted, body})
      {:ok, "local issue"}
    end

    state =
      tui(
        clock: fn -> 0 end,
        id: "example",
        session: session,
        feedback_opts: [
          feedback_store: ledger,
          bug_reports_dir: Path.join(tmp, "reports"),
          submit: submit
        ]
      )

    %{state: state, ledger: ledger, user: user}
  end

  defp open(state, line) do
    assert {{:feedback_anchors, [_ | _]}, form} = state |> command(line) |> workflow_reply()
    form
  end

  defp click(state, label) do
    cells =
      painted_cells(state, %Frame{width: state.terminal.width, height: state.terminal.height})

    cell = label_cell(cells, label)
    event = %Mouse{kind: "down", button: "left", x: cell.col, y: cell.row}
    assert {:noreply, next} = TUI.handle_event(event, state)
    next
  end

  test "review anchors, preserve pasted prose and edit any answer before an explicit save", ctx do
    form = open(ctx.state, "/feedback")
    assert form.modal.kind == :feedback
    assert screen(press(form, "enter")) =~ "some words"

    assert {:noreply, draft} =
             TUI.handle_event(%Paste{content: "Run the formatter\r\nthen test"}, form)

    anchor = press(draft, "enter")
    assert screen(anchor) =~ "Please format"
    chosen = anchor |> click("Please format") |> press("enter")
    assert screen(chosen) =~ "Please format"
    review = chosen |> press("down") |> press("enter") |> press("enter") |> press("enter")
    assert review.modal.review?
    assert screen(review) =~ "Run the formatter"
    assert screen(review) =~ "then test"
    assert screen(review) =~ "Please format"
    assert screen(review) =~ "Bug"
    refute Map.has_key?(review.history, :dispatch)
    assert review.lines == []
    assert typed(review) == ""
    assert {:noreply, ^review} = TUI.handle_event(%{key("enter") | kind: "repeat"}, review)

    edited = review |> press("up") |> press("enter")
    assert TUI.Wizard.current(edited.modal).id == :durability
    ready = edited |> press("down") |> press("enter")
    assert ready.modal.review?
    assert screen(ready) =~ "Always"

    assert {{:feedback_result, {:ok, id}}, closed} = ready |> click("Save") |> workflow_reply()
    assert closed.modal == nil
    assert {:ok, [raw | _]} = Store.read(ctx.ledger, id)
    assert raw.raw_text == "Run the formatter\nthen test"
    assert raw.type == :bug
    assert raw.durability == :standing_rule
    assert raw.provenance["entry_id"] == ctx.user.id
    refute_receive {:submitted, _}, 20
  end

  test "escape and /cancel dismiss without echo or write, including while reading anchors", ctx do
    waiting = command(ctx.state, "/feedback discard")
    {_, gone} = waiting |> press("esc") |> workflow_reply()
    assert gone.modal == nil
    assert gone.conversation.feedback == nil
    assert gone.lines == []

    for line <- ["/feedback", "/feedback discard"] do
      form = open(ctx.state, line)
      cancelled = command(form, "/cancel")
      assert cancelled.modal == nil
      assert cancelled.lines == []
      assert typed(cancelled) == ""
      refute Map.has_key?(cancelled.history, :dispatch)
    end

    refute File.exists?(Path.join(ctx.tmp_dir, "ledger"))
  end

  test "back from a note edit updates the review and stray letters cannot block saving", ctx do
    form = open(ctx.state, "/feedback Old draft")
    review = Enum.reduce(1..4, form, fn _, state -> press(state, "enter") end)
    editing = review |> press("down") |> press("enter") |> press("end") |> type(" corrected")
    updated = press(editing, "back_tab")
    assert updated.modal.review?
    assert screen(updated) =~ "Old draft corrected"

    assert {{:feedback_result, {:ok, id}}, _} =
             updated |> press("x") |> press("enter") |> workflow_reply()

    assert {:ok, [raw | _]} = Store.read(ctx.ledger, id)
    assert raw.raw_text == "Old draft corrected"
  end

  test "a failed save retains multiline feedback and the exact answers for retry", ctx do
    ledger = Path.join(ctx.tmp_dir, "ledger")
    File.write!(ledger, "fixture blocks directory creation")
    form = open(ctx.state, "/feedback") |> type("One") |> press("enter", ["shift"]) |> type("Two")
    anchors = press(form, "tab")
    last = press(anchors, "page_down")
    assert last.modal.selected > 0
    first = press(last, "page_up")
    assert first.modal.selected == 0

    review = Enum.reduce(1..4, first, fn _, state -> press(state, "enter") end)
    saving = press(review, "enter")
    assert saving.modal.phase == :saving
    assert press(saving, "esc").modal == saving.modal
    assert {{:feedback_result, {:error, _}}, failed} = workflow_reply(saving)
    assert failed.modal.answers == review.modal.answers
    assert failed.modal.review?
    assert screen(failed) =~ "Could not save"
    assert failed.modal.phase == :editing
    File.rm!(ledger)
    assert {{:feedback_result, {:ok, id}}, done} = failed |> press("enter") |> workflow_reply()
    assert done.modal == nil
    assert {:ok, [raw | _]} = Store.read(ctx.ledger, id)
    assert raw.raw_text == "One\nTwo"
  end

  test "a review is scoped to the original session even after navigating back", ctx do
    kind = open(ctx.state, "/feedback Test earlier") |> press("tab")
    anchor = press(kind, "left")
    assert TUI.Wizard.current(anchor.modal).id == :anchor
    review = Enum.reduce(1..4, anchor, fn _, state -> press(state, "enter") end)
    assert review.modal.review?
    changed = press(%{review | id: "other"}, "enter")
    assert changed.modal == nil
    assert screen(changed) =~ "Feedback was not saved"
    refute File.exists?(Path.join(ctx.tmp_dir, "ledger"))
  end

  test "small windows cannot save a clipped review or a form disallowed by a new policy", ctx do
    form = open(ctx.state, "/feedback choose another tool")
    review = Enum.reduce(1..4, form, fn _, s -> press(s, "enter") end)
    assert review.modal.review?
    assert {:noreply, tiny} = TUI.handle_event(%Resize{width: 20, height: 6}, review)
    assert press(tiny, "enter").modal.review?
    denied = put_in(review.tool_choices.command_policy, fn _ -> {:deny, "Feedback disabled"} end)
    assert screen(press(denied, "enter")) =~ "Feedback disabled"
    refute File.exists?(Path.join(ctx.tmp_dir, "ledger"))
  end

  test "bug drafts arrive in the TUI, edits require another preview and only explicit submit publishes",
       ctx do
    assert {{:bug_report_result, {:ok, original}}, inspected} =
             ctx.state |> command("/feedback bug turn 3 formatter failed") |> workflow_reply()

    assert inspected.conversation.bug_report.phase == :reviewed
    assert inspected.modal.kind == :inspector
    assert screen(inspected) =~ "Nothing submitted"
    assert screen(inspected) =~ "/feedback bug submit"
    assert screen(press(inspected, "tab")) =~ "formatter failed"
    assert inspected.lines == []
    refute_receive {:submitted, _}, 20

    File.write!(original.path, original.body <> "\nEdited summary\n")

    assert {{:bug_submit_result, {:preview, revised}}, changed} =
             inspected |> press("esc") |> command("/feedback bug submit") |> workflow_reply()

    assert revised.body =~ "Edited summary"
    assert changed.conversation.bug_report.phase == :reviewed
    refute_receive {:submitted, _}, 20

    assert {{:bug_submit_result, {:ok, "local issue"}}, done} =
             changed |> press("esc") |> command("/feedback bug submit") |> workflow_reply()

    assert_receive {:submitted, body}
    assert body == revised.body
    assert done.conversation.bug_report == nil
    assert screen(done) =~ "local issue"
  end

  test "queued text cannot submit a later draft and submission failures stay retryable", ctx do
    {_, preview} = ctx.state |> command("/feedback bug") |> workflow_reply()
    ready = press(preview, "esc")
    queued = put_in(ready.history.queued, ["/feedback bug submit"])
    assert {:noreply, skipped} = TUI.Submission.continue_queued(queued)
    assert skipped.history.queued == []
    assert skipped.conversation.bug_report.phase == :reviewed
    assert screen(skipped) =~ "directly"
    refute_receive {:submitted, _}, 20

    retry = put_in(skipped.feedback_opts[:submit], fn _ -> {:error, "temporarily offline"} end)
    {_, failed} = retry |> command("/feedback bug submit") |> workflow_reply()
    assert failed.conversation.bug_report.phase == :reviewed
    assert screen(failed) =~ "temporarily offline"
  end

  test "a long note is paged before saving and its review can reopen the original editor", ctx do
    note = String.duplicate("Keep indentation.\n", 22) <> "One final sentence."
    form = open(ctx.state, "/feedback " <> note)
    review = Enum.reduce(1..4, form, fn _, current -> press(current, "enter") end)
    assert screen(review) =~ "More"
    next = press(review, "enter")
    assert next.modal.body_scroll > 0
    refute Map.has_key?(next.history, :dispatch)
    last = Enum.reduce(1..5, next, fn _, state -> press(state, "page_down") end)
    assert screen(last) =~ "One final sentence."
    assert screen(last) =~ "Save"
    edit = last |> press("down") |> press("enter")
    assert TUI.Wizard.current(edit.modal).id == :text
    assert ExRatatui.textarea_get_value(edit.modal.editor) == note
    assert press(edit, "esc").modal == nil
  end

  test "no error turn and rejected drafts leave feedback available", ctx do
    assert {{:bug_report_result, {:error, _}}, failed} =
             ctx.state |> command("/feedback bug turn 91") |> workflow_reply()

    assert failed.conversation.bug_report == nil
    assert screen(failed) =~ "no completed error turn"
    denied = put_in(failed.tool_choices.command_policy, fn _ -> {:deny, "blocked"} end)
    assert command(denied, "/feedback bug").conversation.bug_report == nil
    assert command(denied, "/feedback").conversation.feedback == nil
    assert open(failed, "/feedback").modal.kind == :feedback
  end
end
