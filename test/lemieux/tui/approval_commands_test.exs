defmodule Lemieux.TUI.ApprovalCommandsTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport
  alias ExRatatui.Event.{Key, Mouse, Paste, Resize}
  alias Lemieux.TUI

  defp waiting do
    tui(session: fake_session(snapshot("01WAIT")))
    |> put_in([Access.key!(:conversation), Access.key!(:busy?)], true)
    |> park("call_b", "notes.txt")
    |> park("call_a", "sketch.md")
  end

  defp park(state, id, path) do
    info(state, {:tool_approval, %{id: id, name: "read", arguments: %{"path" => path}}})
  end

  for name <- ~w(approve deny) do
    test "a bare /#{name} and a repeating Enter answer the oldest call only" do
      answered = command(waiting(), "/" <> unquote(name))
      assert_receive {:resolved, "call_b", decision}

      if unquote(name == "approve"),
        do: assert(decision == :allow),
        else: assert(match?({:deny, _}, decision))

      assert [%{call_id: "call_a"}] = answered.conversation.approvals
      repeat = %Key{code: "enter", modifiers: [], kind: "repeat"}
      assert {:noreply, same} = TUI.handle_event(repeat, answered)
      assert same.conversation == answered.conversation
      refute_received {:resolved, "call_a", _}
    end

    test "/#{name} choices show oldest first and only complete the selected call" do
      prefix = "/" <> unquote(name) <> " "
      state = type(waiting(), prefix)
      assert [first, second] = suggestions(state).items
      assert first =~ "notes.txt"
      assert second =~ "sketch.md"
      frame = screen_at(state, %ExRatatui.Frame{width: 48, height: 16})
      assert frame =~ "Enter fill only"
      refute frame =~ "Enter steer"
      refute frame =~ "Tab queue"
      chosen = state |> press("down") |> press("enter")
      assert typed(chosen) == prefix <> "call_a"
      refute status_row(chosen) =~ "Enter steer"
      refute_received {:resolved, _, _}
      sent = press(chosen, "enter")
      assert_receive {:resolved, "call_a", _}
      assert [%{call_id: "call_b"}] = sent.conversation.approvals
    end
  end

  test "repeating submit cannot send an exact decision or a rebinding" do
    for {code, opts} <- [{"enter", []}, {"f2", [keys: %{"f2" => "submit"}]}] do
      s =
        tui([session: fake_session(snapshot("01KEY"))] ++ opts)
        |> park("call_b", "notes.txt")
        |> type("/approve call_b")

      repeated = %Key{code: code, modifiers: [], kind: "repeat"}
      assert {:noreply, same} = TUI.handle_event(repeated, s)
      assert typed(same) == "/approve call_b"
      refute_received {:resolved, _, _}
      assert press(same, code).conversation.approvals == []
      assert_receive {:resolved, "call_b", :allow}
    end
  end

  test "a completed denial whose target disappears never becomes a reason to deny another call" do
    selected = waiting() |> type("/deny ") |> press("down") |> press("tab")
    assert typed(selected) == "/deny call_a"

    stale =
      selected |> info({:approval_result, "call_a", :ok}) |> type(" not yet") |> press("enter")

    assert [%{call_id: "call_b"}] = stale.conversation.approvals
    assert stale.terminal.feedback.text =~ "no longer waiting"
    refute_received {:resolved, _, _}
  end

  test "spacing around a denial still binds the decision to the named call" do
    for draft <- [" /deny call_a", "/deny   call_a", "/deny call_a  "] do
      stale =
        waiting()
        |> type(draft)
        |> info({:approval_result, "call_a", :ok})
        |> type(" not yet")
        |> press("enter")

      assert [%{call_id: "call_b"}] = stale.conversation.approvals
      assert stale.terminal.feedback.text =~ "no longer waiting"
      refute_received {:resolved, _, _}
    end
  end

  test "surrounding pasted whitespace cannot skip the group review" do
    for decision <- ["/approve all\u00A0", "\u00A0/deny all"] do
      review = command(waiting(), decision)
      assert %{kind: :approval_review} = review.modal
      assert length(review.conversation.approvals) == 2
      refute_received {:resolved, _, _}
    end
  end

  test "a host may refuse a particular call before the group applies" do
    policy = fn
      {:approve, "call_a"} -> {:deny, "Review with the host"}
      _ -> :allow
    end

    restricted = put_in(waiting().tool_choices.command_policy, policy)
    result = restricted |> command("/approve all") |> press("y")
    assert screen(result) =~ "Review with the host"
    refute_received {:resolved, _, _}
  end

  test "bulk review names each target, requires a separate key and rejects a changed set" do
    review = command(waiting(), "/approve all")
    assert Enum.map_join(painted_cells(review), & &1.symbol) =~ "Approve 2 calls"
    assert screen(review) =~ "notes.txt"
    assert screen(review) =~ "sketch.md"
    assert press(review, "enter").modal == review.modal
    refute_received {:resolved, _, _}
    stale = review |> park("call_c", "other.txt") |> press("y")
    assert stale.modal == nil
    assert stale.terminal.feedback.text =~ "changed"
    refute_received {:resolved, _, _}
    confirmed = command(stale, "/approve all") |> press("y")
    assert confirmed.conversation.approvals == []
    for id <- ~w(call_b call_a call_c), do: assert_receive({:resolved, ^id, :allow})
  end

  test "a long batch requires the last page and an explicit click on the confirmation" do
    queued = Enum.reduce(1..12, waiting(), &park(&2, "read_#{&1}", "file_#{&1}.txt"))
    review = command(queued, "/deny all")
    frame = %ExRatatui.Frame{width: 34, height: 12}
    assert {:noreply, first} = TUI.handle_event(%Resize{width: 34, height: 12}, review)
    assert screen_at(first, frame) =~ "Review more"
    assert press(first, "y").modal == first.modal
    assert {:noreply, pasted} = TUI.handle_event(%Paste{content: "y"}, first)
    assert pasted.modal == first.modal
    assert {:noreply, next} = TUI.handle_event(%Mouse{kind: "scroll_down"}, first)
    assert next.modal.offset > 0
    assert press(next, "page_up").modal.offset == 0
    last = Enum.reduce(1..6, next, fn _, s -> press(s, "page_down") end)
    assert screen_at(last, frame) =~ "file_12.txt"
    cell = label_cell(painted_cells(last, frame), "[y Confirm]")
    event = %Mouse{kind: "down", button: "left", y: cell.row, x: cell.col + 14}
    assert {:noreply, outside} = TUI.handle_event(event, last)
    assert outside.modal == last.modal
    refute_received {:resolved, _, _}
    assert {:noreply, done} = TUI.handle_event(%{event | x: cell.col}, last)
    assert done.modal == nil
    assert done.conversation.approvals == []

    for call <- queued.conversation.approvals do
      id = call.call_id
      assert_receive {:resolved, ^id, {:deny, _}}
    end
  end

  test "bulk review can be cancelled and cannot be confirmed at a hidden size" do
    review = command(waiting(), "/deny all wrong folder")
    assert screen(review) =~ "wrong folder"
    assert {:noreply, tiny} = TUI.handle_event(%Resize{width: 15, height: 4}, review)
    assert press(tiny, "y").modal != nil
    assert press(tiny, "esc").modal == nil
    refute_received {:resolved, _, _}
    assert press(review, "y").conversation.approvals == []
    for id <- ~w(call_b call_a), do: assert_receive({:resolved, ^id, {:deny, "wrong folder"}})
  end
end
