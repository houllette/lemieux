defmodule Lemieux.Agent.Team.BoardTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team.Board
  alias Lemieux.ID
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Supervisor, as: Runtime
  alias Lemieux.Transcript
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @roster %{"alice" => %{}, "bob" => %{}, "blind" => %{"independent" => true}}

  setup {SessionFixtures, :runtime}

  setup context do
    {lead, provider} = SessionFixtures.start_session(context, [], tools: [])
    id = Session.id(lead)
    %{lead: lead, id: id, board: Board.restore(id, "run", []), provider: provider}
  end

  test "a direct message is committed before acknowledgement and delivery survives process loss",
       ctx do
    %{lead: lead, id: id, board: board, store: store, provider: provider, runtime: runtime} = ctx

    attrs = %{
      "action" => "message",
      "to" => "bob",
      "text" => "Try this fixture",
      "kind" => "evidence",
      "task_id" => "t-1",
      "evidence" => ["fixture.json:L1"],
      "key" => "first"
    }

    assert {:ok, sent, %{"from" => "alice", "seq" => 1, "id" => receipt} = message} =
             send_command(lead, board, "alice", attrs)

    assert message["kind"] == "evidence"
    assert message["task_id"] == "t-1"
    assert message["evidence"] == ["fixture.json:L1"]
    refute Map.has_key?(message, "key")
    assert {:ok, entries} = Store.read(store, id)
    assert Board.restore(id, "run", entries) == sent

    assert Board.pending(sent, "bob") == [message]
    assert sent.peer_messages == %{"sent" => 1, "delivered" => 0}
    assert Board.pending(sent, "alice") == []
    assert Board.pending(sent, "lead") == []
    assert Board.cursor(sent, "bob") == 0
    assert messages(lead, sent, "bob", "inbox") == [message]
    assert messages(lead, sent, "alice", "outbox") == [message]
    assert messages(lead, sent, "lead", "board") == []
    assert Board.history(sent) == [message]

    assert :ok = DynamicSupervisor.terminate_child(Runtime.session_supervisor(runtime), lead)

    assert {:ok, session} =
             Lemieux.resume_session(
               supervisor: runtime,
               store: store,
               provider: provider,
               resume: id
             )

    restored = Board.restore(id, "run", Session.snapshot(session).entries)
    assert {:ok, ^restored, ^message} = send_command(session, restored, "alice", attrs)

    assert {:error, :key_conflict} =
             send_command(session, restored, "alice", %{attrs | "text" => "Different"})

    assert {:ok, delivered} = Board.ack(session, restored, "bob", [receipt])
    assert Board.pending(delivered, "bob") == []
    assert Board.cursor(delivered, "bob") == 1
    assert {:ok, ^delivered} = Board.ack(session, delivered, "bob", [receipt])
    assert messages(session, delivered, "bob", "inbox") == [message]
    assert {:ok, entries} = Store.read(store, id)
    assert Board.restore(id, "run", entries) == delivered
    assert Scripted.requests(provider) == []
  end

  test "topic delivery uses the audience at publication and preserves independent cursors", ctx do
    %{lead: lead, board: board, store: store, id: id} = ctx
    topic = %{"action" => "subscribe", "topic" => "protocol"}

    post = %{
      "action" => "message",
      "topic" => "protocol",
      "text" => "units: ms",
      "kind" => "decision"
    }

    assert Board.topics(board, "lead") == ["team"]

    assert {:ok, board, %{"topics" => ["protocol", "team"]}} =
             send_command(lead, board, "lead", topic)

    assert {:ok, ^board, _} = send_command(lead, board, "lead", topic)
    assert {:ok, board, first} = send_command(lead, board, "alice", post)
    assert {:ok, board, _} = send_command(lead, board, "bob", topic)

    assert {:ok, board, second} =
             send_command(
               lead,
               board,
               "alice",
               Map.merge(post, %{"text" => "updated", "reply_to" => first["id"]})
             )

    assert {:ok, board, %{"topics" => ["team"]}} =
             send_command(lead, board, "lead", %{topic | "action" => "unsubscribe"})

    assert {:ok, board, third} = send_command(lead, board, "alice", post)
    assert Board.pending(board, "lead") == [first, second]
    assert Board.pending(board, "bob") == [second, third]
    assert messages(lead, board, "bob", "board") == [first, second, third]
    assert messages(lead, board, "bob", "inbox") == [second, third]
    assert messages(lead, board, "alice", "outbox") == [first, second, third]
    assert {:error, :invalid_receipt} = Board.ack(lead, board, "lead", [second["id"]])
    assert {:error, :invalid_receipt} = Board.ack(lead, board, "bob", [first["id"]])

    assert {:ok, board} = Board.ack(lead, board, "lead", [first["id"]])
    assert Board.pending(board, "lead") == [second]
    assert {:ok, board} = Board.ack(lead, board, "lead", [first["id"], second["id"]])
    assert Board.pending(board, "lead") == []
    assert Board.pending(board, "bob") == [second, third]

    assert {:ok, board, fourth} = send_command(lead, board, "lead", %{post | "topic" => "team"})
    assert Board.pending(board, "lead") == []
    assert Board.pending(board, "bob") == [second, third, fourth]
    assert Board.pending(board, "alice") == [fourth]
    assert Board.pending(board, "blind") == []

    assert {:ok, ^board, %{"messages" => [^fourth]}} =
             send_command(lead, board, "alice", %{"action" => "board", "topic" => "team"})

    assert {:ok, entries} = Store.read(store, id)
    assert Board.restore(id, "run", entries) == board
  end

  test "independent reviewers can exchange direct messages with the lead only", %{
    lead: lead,
    board: board
  } do
    direct = %{"action" => "message", "to" => "blind", "text" => "Independent assessment?"}

    assert {:error, :independent_review} = send_command(lead, board, "alice", direct)

    assert {:error, :independent_review} =
             send_command(lead, board, "blind", %{direct | "to" => "alice"})

    for action <- ~w(subscribe unsubscribe board message) do
      assert {:error, :independent_review} =
               send_command(lead, board, "blind", %{
                 "action" => action,
                 "topic" => "team",
                 "text" => "Hi"
               })
    end

    assert {:ok, board, request} = send_command(lead, board, "lead", direct)

    reply = %{
      "action" => "message",
      "to" => "lead",
      "reply_to" => request["id"],
      "text" => "Confirmed"
    }

    assert {:ok, board, response} = send_command(lead, board, "blind", reply)
    assert Board.pending(board, "blind") == [request]
    assert Board.pending(board, "lead") == [response]
    assert Board.pending(board, "alice") == []

    assert {:ok, ^board, %{"messages" => [^response], "topics" => []}} =
             send_command(lead, board, "blind", %{"action" => "outbox"})
  end

  test "identities and receipt IDs come from the coordinator and retries are scoped to a sender",
       %{lead: lead, board: board} do
    attrs = %{
      "action" => "message",
      "text" => "check this",
      "key" => "1",
      "from" => "lead",
      "id" => "spoof",
      "to" => "bob",
      "seq" => 99,
      "audience" => ["blind"]
    }

    assert {:ok, board, %{"from" => "alice", "seq" => 1} = first} =
             send_command(lead, board, "alice", attrs)

    assert first["id"] != "spoof"
    assert {:ok, board, second} = send_command(lead, board, "lead", attrs)
    assert first["id"] != second["id"]
    assert Board.pending(board, "blind") == []

    assert {:error, :invalid_reply} =
             send_command(lead, board, "lead", Map.put(attrs, "reply_to", first["id"]))

    topic = %{"action" => "message", "topic" => "team", "text" => "hello"}
    assert {:ok, board, thread} = send_command(lead, board, "alice", topic)

    for id <- [first["id"], "missing", thread["id"]] do
      assert {:error, :invalid_reply} =
               send_command(
                 lead,
                 board,
                 "alice",
                 Map.merge(topic, %{"reply_to" => id, "topic" => "other"})
               )
    end
  end

  test "reused boards on a new run or a fork never carry old messages or subscriptions", ctx do
    %{lead: lead, board: board, id: id, store: store, runtime: runtime, provider: provider} = ctx
    sub = %{"action" => "subscribe", "topic" => "spec"}
    posting = %{"action" => "message", "topic" => "spec", "text" => "decision", "key" => "x"}
    assert {:ok, before_post, _} = send_command(lead, board, "bob", sub)
    assert {:ok, sent, prior} = send_command(lead, before_post, "alice", posting)
    assert {:error, {:conflict, 2}} = send_command(lead, before_post, "bob", posting)
    assert {:error, {:conflict, 2}} = send_command(lead, board, "alice", posting)

    assert {:ok, copy} = Transcript.fork(store, id)

    assert {:ok, fork} =
             Lemieux.resume_session(
               supervisor: runtime,
               provider: provider,
               store: store,
               resume: copy
             )

    assert {:error, :wrong_lead} = send_command(fork, sent, "alice", sub)
    fresh = Board.restore(copy, "run", Session.snapshot(fork).entries)
    assert Board.history(fresh) == []
    assert Board.topics(fresh, "bob") == ["team"]
    assert {:ok, new_copy, message} = send_command(fork, fresh, "alice", posting)
    assert message["id"] != prior["id"]
    assert Board.pending(new_copy, "bob") == []

    next = Board.restore(id, "run2", Session.snapshot(lead).entries)
    assert Board.history(next) == []
    assert {:ok, other, _} = send_command(lead, next, "bob", posting)
    entries = Session.snapshot(lead).entries
    assert Board.restore(id, "run2", entries) == other
    assert Board.history(Board.restore(id, "run", entries)) == [prior]
  end

  test "large posts are paged by encoded bytes and cannot strand the next delivery", %{
    lead: lead,
    board: board
  } do
    payload = String.duplicate(~s("), 4096)
    attrs = %{"action" => "message", "text" => payload, "to" => "bob"}
    assert {:ok, board, first} = send_command(lead, board, "lead", attrs)
    assert {:ok, board, second} = send_command(lead, board, "lead", attrs)
    assert byte_size(JSON.encode!([first, second])) > 16_384
    assert Board.pending(board, "bob") == [first]

    assert {:ok, ^board, %{"messages" => [^first], "next_after" => seq}} =
             send_command(lead, board, "bob", %{"action" => "inbox"})

    assert seq == first["seq"]

    assert {:ok, ^board, %{"messages" => [^second], "next_after" => nil}} =
             send_command(lead, board, "bob", %{"action" => "inbox", "after" => seq})

    assert {:ok, board} = Board.ack(lead, board, "bob", [first["id"]])
    assert Board.pending(board, "bob") == [second]

    assert {:error, :invalid_message} =
             send_command(lead, board, "lead", %{attrs | "text" => String.duplicate(<<1>>, 4096)})
  end

  test "the human sees recent messages while delivery batches drain from the front", %{
    lead: lead,
    board: board
  } do
    {messages, board} =
      Enum.map_reduce(1..10, board, fn n, current ->
        attrs = %{"action" => "message", "text" => "notice #{n}", "to" => "bob"}
        assert {:ok, next, message} = send_command(lead, current, "alice", attrs)
        {message, next}
      end)

    assert Board.history(board) == Enum.drop(messages, 2)
    assert Board.history(board, %{"after" => 0}) == Enum.take(messages, 8)
    assert Board.pending(board, "bob") == Enum.take(messages, 8)

    assert {:error, :invalid_receipt} =
             Board.ack(lead, board, "bob", Enum.map(messages, & &1["id"]))

    assert {:ok, board} =
             Board.ack(lead, board, "bob", Enum.map(Enum.take(messages, 8), & &1["id"]))

    assert Board.pending(board, "bob") == Enum.drop(messages, 8)
  end

  test "a direct answer to a question wakes its author without causing a reply loop", ctx do
    question = %{"action" => "message", "to" => "bob", "kind" => "question", "text" => "Units?"}
    assert {:ok, first, ask} = send_command(ctx.lead, ctx.board, "alice", question)
    assert {:ok, second} = Board.ack(ctx.lead, first, "bob", [ask["id"]])
    assert second.peer_messages == %{"sent" => 1, "delivered" => 1}
    answer = %{"action" => "message", "to" => "alice", "text" => "ms", "reply_to" => ask["id"]}
    assert {:ok, third, reply} = send_command(ctx.lead, second, "bob", answer)
    assert Board.directed?(third, "alice")

    thanks = %{
      "action" => "message",
      "to" => "bob",
      "text" => "Thanks",
      "reply_to" => reply["id"]
    }

    assert {:ok, fourth, _} = send_command(ctx.lead, third, "alice", thanks)
    refute Board.directed?(fourth, "bob")
  end

  test "a direct handoff behind a page of topic questions is visible until acknowledged", ctx do
    %{lead: lead, board: board} = ctx

    attrs = %{
      "action" => "message",
      "kind" => "question",
      "topic" => "team",
      "text" => "Any updates?"
    }

    board =
      Enum.reduce(1..8, board, fn _, current ->
        assert {:ok, next, _} = send_command(lead, current, "alice", attrs)
        next
      end)

    refute Board.directed?(board, "bob")

    reply = %{
      "action" => "message",
      "to" => "bob",
      "kind" => "handoff",
      "text" => "Verify the patch"
    }

    assert {:ok, board, handoff} = send_command(lead, board, "alice", reply)
    batch = Board.pending(board, "bob")
    refute handoff in batch
    assert Board.directed?(board, "bob")
    refute Board.directed?(board, "alice")
    assert {:ok, board} = Board.ack(lead, board, "bob", Enum.map(batch, & &1["id"]))
    assert Board.directed?(board, "bob")
    assert {:ok, board} = Board.ack(lead, board, "bob", [handoff["id"]])
    refute Board.directed?(board, "bob")
    assert {:ok, board, _} = send_command(lead, board, "alice", %{reply | "kind" => "question"})
    assert Board.directed?(board, "bob")
  end

  test "the human can search the whole board by topic, member or direct conversation", %{
    lead: lead,
    board: board
  } do
    dm = %{"action" => "message", "text" => "hello", "to" => "bob"}
    shared = %{"action" => "message", "text" => "contract", "topic" => "api"}
    assert {:ok, board, first} = send_command(lead, board, "alice", dm)
    assert {:ok, board, second} = send_command(lead, board, "bob", shared)
    assert {:ok, board, third} = send_command(lead, board, "bob", %{dm | "to" => "alice"})

    busy =
      Enum.reduce(1..9, board, fn _, b ->
        assert {:ok, next, _} = send_command(lead, b, "lead", %{shared | "topic" => "other"})
        next
      end)

    refute first in Board.history(busy)
    assert Board.history(busy, %{"topic" => "api"}) == [second]
    assert Board.history(busy, %{"member" => "bob"}) == [first, second, third]
    assert Board.history(busy, %{"member" => "alice", "after" => first["seq"]}) == [third]
    assert Board.history(busy, %{"topic" => "@bob"}) == [first, third]
    assert Board.history(busy, %{"topic" => "@bob", "after" => first["seq"]}) == [third]

    assert {:error, :invalid_page} =
             send_command(lead, busy, "alice", %{"action" => "board", "topic" => "@bob"})
  end

  test "unknown or malformed board records cannot force deliveries or skip pending work", ctx do
    %{lead: lead, board: board, id: id} = ctx
    attrs = %{"action" => "message", "text" => "data", "to" => "bob"}
    assert {:ok, sent, message} = send_command(lead, board, "alice", attrs)
    wrong_scope = Map.merge(message, %{"seq" => 2, "id" => "team:" <> ID.generate()})

    topic =
      message
      |> Map.delete("to")
      |> Map.merge(%{"topic" => "team", "seq" => 3, "id" => "team:" <> ID.generate()})

    events = [
      %{"message" => wrong_scope, "audience" => ["blind"], "key" => nil},
      %{"message" => topic, "audience" => List.duplicate("blind", 64), "key" => nil},
      %{"message" => [], "audience" => 1, "key" => nil},
      %{"member" => "alice", "topics" => "not a list"},
      %{"member" => "bob", "through" => 1_000},
      %{"member" => "bob", "through" => 2},
      %{"member" => "bob", "through" => 1, "topics" => ["api"]},
      %{"member" => "alice", "topics" => ["api", "api"]},
      %{"unknown" => true}
    ]

    rev =
      Enum.reduce(events, sent.revision, fn event, current ->
        data = Map.merge(event, %{"lead_id" => id, "team_id" => "run"})

        assert {:ok, %{revision: next}} =
                 Session.put_document(lead, "lemieux.team.board", current, data)

        next
      end)

    recovered = Board.restore(id, "run", Session.snapshot(lead).entries)
    assert recovered.revision == rev
    assert Board.history(recovered) == [message]
    assert Board.cursor(recovered, "bob") == 0
    assert Board.topics(recovered, "bob") == ["team"]
    assert Board.pending(recovered, "blind") == []
    assert Board.pending(recovered, "bob") == [message]
    assert Board.topics(recovered, "alice") == ["team"]
    assert {:ok, acked} = Board.ack(lead, recovered, "bob", [message["id"]])
    assert Board.pending(acked, "bob") == []
  end

  test "rejects malformed, misdirected and out-of-bounds commands before persisting", %{
    lead: lead,
    board: board
  } do
    assert "message" in Board.actions()
    refute "ack" in Board.actions()
    assert "result" in Board.properties()["kind"]["enum"]
    assert Map.has_key?(Board.properties(), "reply_to")

    attrs = %{"action" => "message", "to" => "lead", "text" => "hi"}
    assert {:error, :unknown_member} = send_command(lead, board, "nobody", attrs)
    assert {:error, :unknown_member} = send_command(lead, board, "bob", %{attrs | "to" => "gone"})
    assert {:error, :self_message} = send_command(lead, board, "lead", attrs)

    assert {:error, :invalid_board_action} =
             send_command(lead, board, "bob", %{"action" => "ack"})

    assert {:error, :invalid_topic} =
             send_command(lead, board, "bob", %{"action" => "subscribe", "topic" => "#?"})

    assert {:error, :invalid_page} =
             send_command(lead, board, "bob", %{"action" => "inbox", "after" => -1})

    for fields <- [
          %{"to" => nil},
          %{"topic" => "team"},
          %{"text" => "   "},
          %{"text" => <<255>>},
          %{"text" => String.duplicate("é", 2049)},
          %{"kind" => "arbitrary"},
          %{"task_id" => 1},
          %{"evidence" => [""]},
          %{"evidence" => List.duplicate("ref", 9)},
          %{"evidence" => %{}},
          %{"key" => String.duplicate("k", 201)},
          %{"reply_to" => 1}
        ] do
      assert {:error, :invalid_message} =
               send_command(lead, board, "bob", Map.merge(attrs, fields))
    end

    assert {:ok, %{revision: 0, value: nil}} = Session.document(lead, "lemieux.team.board")

    full =
      Enum.reduce(1..15, board, fn n, current ->
        attr = %{"action" => "subscribe", "topic" => "t-#{n}"}
        assert {:ok, updated, _} = send_command(lead, current, "lead", attr)
        updated
      end)

    assert {:error, :topic_limit} =
             send_command(lead, full, "lead", %{"action" => "subscribe", "topic" => "T"})
  end

  defp send_command(session, board, name, attrs),
    do: Board.command(session, board, name, attrs, @roster)

  defp messages(lead, board, name, action) do
    assert {:ok, ^board, %{"messages" => messages}} =
             send_command(lead, board, name, %{"action" => action})

    messages
  end
end
