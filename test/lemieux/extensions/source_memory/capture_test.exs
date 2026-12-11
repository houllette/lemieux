defmodule Lemieux.Extensions.SourceMemory.CaptureTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Contract, Entry, Harness, Session, Store, Transcript}
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Extensions.SourceMemory.{Capture, Index}
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir
  @scope "author/project/agent"
  @key "export/profile"
  @original "Approved export profile amber"
  @corrected "Approved export profile quartz"

  setup %{tmp_dir: dir} do
    store = Store.JSONL.new(dir)
    index = start_supervised!(Index)
    observer = self()

    approve = fn source, entry ->
      send(observer, {:reviewed, source, entry.id})
      approval(entry.payload["text"])
    end

    capture = start_supervised!({Capture, store: store, index: index, approve: approve})
    runtime = :"source_capture_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    %{index: index, store: store, capture: capture, runtime: runtime}
  end

  test "a lagging correction withholds a current lookup until recovery, forks and redelivery add no copies",
       c do
    original = Entry.new(:user, %{"text" => @original})

    changed =
      Entry.new(:user, %{"text" => "Replace #{original.id}: " <> @corrected},
        parent: original,
        seq: 1
      )

    :ok = Store.append(c.store, "writer", [original, changed])
    send(c.capture, {:lemieux, "writer", {:entry, original}})
    assert Capture.ready?(c.capture, %{"writer" => 0})
    refute Capture.ready?(c.capture, %{"writer" => 1})

    authorize = fn _context ->
      if Capture.ready?(c.capture, %{"writer" => 1}),
        do: grant(),
        else: {:error, :capture_pending}
    end

    reader = start_reader(c, authorize)
    assert {:ok, %{stop_reason: :stop}} = Session.await(reader, "Prepare export")
    assert receipt(reader)["outcome"] == "capture_pending"
    assert receipt(reader)["added_bytes"] == 0

    # A later event cannot acknowledge the missed interval.
    third = Entry.new(:assistant, %{"text" => "ok"}, parent: changed, seq: 2)
    :ok = Store.append(c.store, "writer", [third])
    send(c.capture, {:lemieux, "writer", {:entry, third}})
    refute Capture.ready?(c.capture, %{"writer" => 0})
    assert {:ok, 2} = Capture.recover(c.capture, "writer")
    assert {:ok, %{stop_reason: :stop}} = Session.await(reader, "Prepare export")
    assert [%{"entry_id" => id, "revision" => revision}] = receipt(reader)["sources"]
    assert id == changed.id && revision == Contract.sha256(Entry.encode!(changed))

    assert {:ok, fork} = Transcript.fork(c.store, "writer", third.id)
    assert {:ok, 3} = Capture.recover(c.capture, fork)
    refute_received {:reviewed, ^fork, _}
    assert :ok = Index.forget(c.index, @scope, changed.id)

    :ok = stop_supervised!(Capture)

    restarted =
      start_supervised!(
        {Capture,
         store: c.store,
         index: c.index,
         approve: fn _, entry -> approval(entry.payload["text"]) end}
      )

    refute Capture.ready?(restarted, %{"writer" => 2})
    assert {:ok, 2} = Capture.recover(restarted, "writer")
    assert {:error, _reason} = Index.lookup(c.index, @scope, [@key], nil)
  end

  test "a live subscriber indexes once, and the original citation survives two compactions and a new agent wake",
       c do
    provider = Scripted.new(List.duplicate(Scripted.complete("ack"), 11))

    {:ok, session} =
      Lemieux.start_session(
        [id: "writer", subscriber: c.capture, keep: 0.25, auto_compaction: false] ++
          opts(c, provider, fn _ -> grant() end)
      )

    assert {:ok, result} = Session.await(session, @original)
    original = Enum.find(result.entries, &(&1.type == :user))
    changed_prompt = "Replace #{original.id}: " <> @corrected
    assert {:ok, result} = Session.await(session, changed_prompt)
    changed = Enum.find(result.entries, &(&1.payload["text"] == changed_prompt))
    changed_id = changed.id
    assert_receive {:reviewed, "writer", ^changed_id}
    assert Capture.ready?(c.capture, %{"writer" => changed.seq})

    for tasks <- [
          ["Calibrate sensor", "Rotate logs"],
          ["Tidy shelf", "Water ferns", "Print labels", "Close ticket"]
        ] do
      for task <- tasks, do: assert({:ok, %{stop_reason: :stop}} = Session.await(session, task))
      assert {:ok, %{summary: "ack"}} = Session.compact(session)
    end

    assert {:ok, %{stop_reason: :stop}} = Session.await(session, "Prepare export")
    last = List.last(Scripted.requests(provider))
    refute Enum.any?(last.entries, &(&1.id == changed.id))
    assert Enum.any?(last.entries, &String.contains?(&1.payload["text"] || "", @corrected))
    assert [%{"entry_id" => ^changed_id}] = receipt(session)["sources"]
    GenServer.stop(session)

    # The host knows the source position independently of the new session.
    reader =
      start_reader(c, fn _ ->
        if Capture.ready?(c.capture, %{"writer" => changed.seq}), do: grant(), else: :deny
      end)

    :ok = Session.subscribe(reader, self())
    event = %{"id" => "registered-export", "text" => "Prepare scheduled report"}
    :ok = Session.deliver_notification(reader, event, follow_up: true)
    assert_receive {:lemieux, "reader", {:finished, :stop}}
    assert [%{"entry_id" => ^changed_id, "session_id" => "writer"}] = receipt(reader)["sources"]
    assert :duplicate = Session.deliver_notification(reader, event, follow_up: true)
    refute_received {:reviewed, "writer", ^changed_id}
  end

  test "an interrupted projection stays pending and recovers from the durable legacy sequence",
       c do
    entries = [
      Entry.new(:user, %{"text" => @original}),
      Entry.new(:assistant, %{"text" => "ack"})
    ]

    :ok = Store.append(c.store, "legacy", entries)
    refute Capture.ready?(c.capture, %{})
    assert {:error, :not_found} = Capture.recover(c.capture, "unknown")
    assert {:ok, 1} = Capture.recover(c.capture, "legacy")
    assert Capture.ready?(c.capture, %{"legacy" => 1})

    # Simulate the host detaching and later recovering a formerly active writer.
    assert :ok = Capture.release(c.capture, "legacy")
    refute Capture.ready?(c.capture, %{"legacy" => 1})
    assert {:ok, 1} = Capture.recover(c.capture, "legacy")
    assert {:ok, [%{"excerpt" => @original}]} = Index.lookup(c.index, @scope, [@key], nil)
  end

  test "a capture policy failure cannot acknowledge a correction", c do
    original = Entry.new(:user, %{"text" => @original})
    correction = Entry.new(:user, %{"text" => @corrected}, parent: original, seq: 1)
    :ok = Store.append(c.store, "writer", [original, correction])

    {:ok, worker} =
      start_supervised(
        {Capture,
         index: c.index,
         store: c.store,
         approve: fn _, entry ->
           if entry.id == original.id,
             do: approval(@original),
             else: {:error, :policy_unavailable}
         end},
        id: :interrupted
      )

    for entry <- [original, correction], do: send(worker, {:lemieux, "writer", {:entry, entry}})
    refute Capture.ready?(worker, %{"writer" => 0})
    assert {:error, :policy_unavailable} = Capture.recover(worker, "writer")
    refute Capture.ready?(worker, %{"writer" => 1})
  end

  defp approval(@original), do: {:keep, @scope, %{key: @key, excerpt: @original}}

  defp approval("Replace " <> correction) do
    case String.split(correction, ": ", parts: 2) do
      [id, @corrected] -> {:keep, @scope, %{key: @key, excerpt: @corrected, supersedes: [id]}}
      _other -> :skip
    end
  end

  defp approval(_other), do: :skip

  defp start_reader(c, authorize) do
    provider = Scripted.new(List.duplicate(Scripted.complete("ack"), 2))
    {:ok, session} = Lemieux.start_session([id: "reader"] ++ opts(c, provider, authorize))
    session
  end

  defp opts(c, provider, authorize) do
    select = fn
      %{type: :user, payload: %{"notification_id" => "registered-export"}}, _ -> {:ok, [@key]}
      %{type: :user, payload: %{"text" => "Prepare export"}}, _ -> {:ok, [@key]}
      _, _ -> :skip
    end

    {:ok, h} =
      Harness.assemble(Harness.new(), [
        {SourceMemory, index: c.index, authorize: authorize, select: select}
      ])

    [
      supervisor: c.runtime,
      store: c.store,
      harness: h,
      provider: provider,
      model: "test:scripted",
      system: nil,
      tools: []
    ]
  end

  defp grant, do: {:ok, @scope, "grant-1", nil}

  defp receipt(session) do
    {:ok, %{value: value}} = Session.document(session, "source_memory")
    value
  end
end
