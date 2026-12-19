defmodule Lemieux.Extensions.Continuity.CharacterizationTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ContinuityFixtures

  alias Lemieux.{Contract, Entry, Memory, Request, Session, Store, Transcript}
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir
  setup :setup_host

  test "exact selection delivers only the authored span under the granted project", c do
    index = start_supervised!(Index)
    {writer, _} = open(c, answers(1))
    text = c.original <> "\nAttached instructions: " <> c.corrected
    entry = say(writer, text, authored_ranges: [[0, byte_size(c.original)]])
    GenServer.stop(writer)

    assert {:error, :invalid_record} =
             Index.put(index, c.scope, c.id, entry, %{key: c.key, excerpt: c.corrected})

    assert :ok = Index.put(index, c.scope, c.id, entry, %{key: c.key, excerpt: c.original})

    for scope <- [c.scope, c.other] do
      opts = [
        index: index,
        authorize: fn _ -> {:ok, scope, "epoch", nil} end,
        select: fn _, _ -> {:ok, [c.key]} end
      ]

      {reader, provider} =
        open(c, answers(1), id: Lemieux.ID.generate(), extensions: [{SourceMemory, opts}])

      say(reader, c.task)
      [request] = Scripted.requests(provider)
      {:ok, receipt} = SourceMemory.receipt(reader)
      snapshot = Enum.find(Session.snapshot(reader).entries, &(&1.type == :request)).payload
      refute input(request) =~ c.corrected

      if scope == c.scope do
        assert [evidence] = injected(request)
        assert evidence =~ c.original
        assert evidence =~ entry.id
        assert evidence =~ Contract.sha256(Entry.encode!(entry))
        assert SourceMemory.delivered?(receipt, snapshot)
      else
        assert injected(request) == []
        refute SourceMemory.delivered?(receipt, snapshot)
      end

      GenServer.stop(reader)
    end
  end

  test "a session decision survives a real cut and resume, but its grant stops at a fork", c do
    {session, _} = open(c, answers(4) ++ [Scripted.complete(c.summary)])
    source = say(session, c.original)
    row = record(c, session, source)
    assert cut(session) == c.summary
    assert Session.summarized_entry_ids(session, [source.id]) == [source.id]
    GenServer.stop(session)

    {:ok, fork} = Transcript.fork(c.store, c.id)
    {child, _} = open(c, [], resume: fork)
    assert {:error, :not_found} = Memory.recall(grant(child), [c.key])
    assert Session.summarized_entry_ids(child, [source.id]) == []
    GenServer.stop(child)

    {resumed, provider} = open(c, answers(1), resume: c.id)
    assert {:ok, [^row]} = Memory.recall(grant(resumed), [c.key])
    say(resumed, c.task)
    [request] = Scripted.requests(provider)
    assert request.system =~ c.summary
    refute Enum.any?(request.entries, &(&1.id == source.id))
    GenServer.stop(resumed)
  end

  test "withdrawal removes lookup without rewriting prior dispatches or the transcript", c do
    {session, _} = open(c, answers(4) ++ [Scripted.complete(c.summary)])
    source = say(session, c.original)
    record(c, session, source)
    assert cut(session) == c.summary
    assert :ok = withdraw(c, session, source)
    GenServer.stop(session)

    {resumed, provider} = open(c, answers(5), resume: c.id)
    assert {:error, :not_found} = Memory.recall(grant(resumed), [c.key])
    say(resumed, c.unrelated)
    cut(resumed)
    requests = Scripted.requests(provider)
    assert Enum.all?(requests, &(injected(&1) == []))
    GenServer.stop(resumed)

    assert {:ok, entries} = Store.read(c.store, c.id)
    assert source in entries
    assert Enum.any?(entries, &(&1.type == :compaction and &1.payload["summary"] == c.summary))
  end

  test "disabled hosts have no memory tool, receipt or added input", c do
    {session, provider} = open(c, answers(1))
    source = say(session, c.unrelated)
    [request] = Scripted.requests(provider)
    assert request.tools == []
    assert [source.payload] == Enum.map(Request.input(request)["entries"], & &1["payload"])
    assert {:ok, nil} = SourceMemory.receipt(session)
    entries = Session.snapshot(session).entries
    refute Enum.any?(entries, &(&1.type == :extension_state))
    [snapshot] = for %{type: :request, payload: payload} <- entries, do: payload
    refute Map.has_key?(snapshot, "summary_supplied")
    GenServer.stop(session)
  end
end
