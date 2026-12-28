defmodule Lemieux.TUI.UnsteerSentTextTest do
  @moduledoc """
  `/unsteer` and Alt-Z revoke by ID. The displayed text can differ from
  the queued prompt after trimming whitespace or prepending a pending note.
  Matching on that text used to leave the steer queued.
  """

  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.Paste
  alias Lemieux.Conversation
  alias Lemieux.TUI

  defp pending?(state), do: state.tools.pending_steer != nil

  test "a steer typed with trailing whitespace is revoked" do
    pending = working() |> type("do this first ") |> press("enter")
    assert_receive {:steered, "do this first"}

    revoked = command(pending, "/unsteer")

    refute pending?(revoked)
    assert screen(revoked) =~ "steer revoked before the next model request"
    refute screen(revoked) =~ "already sent"
  end

  test "a pasted steer ending in a newline is revoked with Alt-Z" do
    {:noreply, pasted} = TUI.handle_event(%Paste{content: "fix the tests\n"}, working())
    pending = press(pasted, "enter")
    assert_receive {:steered, "fix the tests"}

    revoked = press(pending, "z", ["alt"])

    refute pending?(revoked)
    assert status_row(revoked) =~ "steer revoked"
  end

  test "a steer that carried a !command's note is revoked with the note" do
    state = working()
    noted = %{state | conversation: Conversation.note_for_next(state.conversation, "[note] $ ls")}

    pending = noted |> type("stop") |> press("enter")
    assert_receive {:steered, "[note] $ ls\n\nstop"}

    id = pending.tools.pending_steer.id
    revoked = command(pending, "/unsteer")

    refute pending?(revoked)
    assert screen(revoked) =~ "steer revoked before the next model request"

    assert {:error, :already_sent} = Lemieux.Session.revoke_steer(revoked.session, {:id, id})
    assert screen(command(revoked, "/unsteer")) =~ "no steer is waiting"
  end

  test "a steer typed under a running tool call is revoked from where it waits" do
    call = %{id: "bash-1", name: "bash", arguments: %{"command" => "sleep 30"}}
    called = info(working(), {:tool_call, call})

    deferred = called |> type("use the other path ") |> press("enter")
    assert_receive {:steered, "use the other path"}
    assert %{text: "use the other path "} = deferred.tools.pending_steer

    revoked = command(deferred, "/unsteer")

    assert revoked.tools.pending_steer == nil
    assert screen(revoked) =~ "steer revoked before the next model request"
  end
end
