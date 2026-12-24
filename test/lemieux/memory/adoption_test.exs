defmodule Lemieux.Memory.AdoptionTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ContinuityFixtures

  alias Lemieux.{Entry, Memory, Session, Store, Tool}
  alias Lemieux.Extensions.{AgentMemory, Continuity}
  alias Lemieux.Extensions.SourceMemory.Capture
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir
  setup :setup_host

  test "a session checkpoint survives opt-in and a clear allows rollback with memory off", c do
    {old, before} =
      open(c, answers(4) ++ [Scripted.complete("Unverified recap with indigo")],
        extensions: [{AgentMemory, mode: :session}]
      )

    source = say(old, c.original)
    decision = record(c, old, source)
    assert cut(old) =~ "indigo"
    assert Enum.map(hd(Scripted.requests(before)).tools, &Tool.name/1) == ["agent_memory"]
    GenServer.stop(old)
    assert {:ok, original} = Store.read(c.store, c.id)

    policy = [
      authorize: fn id -> {:ok, id, "active", nil} end,
      timeout_ms: 5_000,
      agent_memory: [mode: :session],
      focus: fn query, _ -> if query == c.task, do: {:ok, [c.key]}, else: :skip end
    ]

    script = [Scripted.complete(c.original)] ++ answers(3) ++ [Scripted.complete(c.summary)]

    {managed, provider} =
      open(c, script ++ answers(1), resume: c.id, extensions: [{Continuity, policy}])

    assert {:ok, [^decision]} = Memory.recall(grant(managed), [c.key])
    say(managed, c.task)
    assert [first] = Scripted.requests(provider)

    assert {:ok, %{"outcome" => "selected", "delivered" => true}} =
             Memory.receipt(managed, first.context.request_id, "continuity.recall")

    assert [block] = injected(first)
    assert block =~ source.id and block =~ c.original
    refute input(first) =~ "indigo"
    assert cut(managed) == c.summary
    assert :ok = Memory.forget(grant(managed), c.key, source.id)
    say(managed, c.task)
    last = List.last(Scripted.requests(provider))

    assert {:ok, %{"outcome" => "not_found", "added_bytes" => 0}} =
             Memory.receipt(managed, last.context.request_id, "continuity.recall")

    refute input(last) =~ c.original

    # Clear while the projection can still check its dependencies.
    # Unmounting alone would restore the previous summary's normal framing.
    assert {:ok, _} = Session.clear(managed)
    GenServer.stop(managed)
    {off, resumed} = open(c, answers(5), resume: c.id)
    assert {:error, :not_found} = Memory.recall(grant(off), [c.key])
    say(off, c.task)
    assert cut(off) == "ok"
    requests = Scripted.requests(resumed)
    assert length(requests) == 5

    for request <- requests do
      assert request.tools == []
      assert injected(request) == []
      refute input(request) =~ ~r/amber|indigo/i
    end

    assert {:error, :withdrawn} =
             Memory.record(grant(off), {c.id, source}, %{key: c.key, excerpt: c.original})

    GenServer.stop(off)
    assert {:ok, appended} = Store.read(c.store, c.id)
    assert Enum.take(appended, length(original)) == original
  end

  test "partial recovery respects opt-in, disabled intervals, approved backfill and retirement",
       c do
    # These old entries have no sequence links. The host stored stable
    # approval IDs and the last physical position, including skips.
    entries =
      for {id, text} <- [
            {"prior", "Private before enrollment"},
            {"manual", "Approved historical unit"},
            {"active", c.original},
            {"disabled", "Private during opt-out"},
            {"correction", c.corrected}
          ] do
        %{Entry.new(:user, %{"text" => text}, id: id) | v: 1}
      end

    assert :ok = Store.append(c.store, c.id, entries)
    assert {:ok, ^entries} = Store.read(c.store, c.id)

    plans = %{
      "manual" => %{id: "authorized-backfill"},
      "active" => %{id: c.key},
      "correction" => :pending
    }

    {worker, reader, writer} = recoverable(c, plans)
    assert {:error, :awaiting_approval} = Capture.recover(worker, c.id)
    refute Capture.ready?(worker, %{c.id => 4})
    assert {:error, :capture_pending} = Episodes.search(reader, %{kind: :decision})
    active = Enum.at(entries, 2)

    assert {:ok, predecessor} =
             Episodes.revision(writer, plans["active"], [{c.id, active, span(active), 2}])

    plans = %{plans | "correction" => %{id: c.key, supersedes: [predecessor]}}
    stop_projection()

    {worker, reader, writer} = recoverable(c, plans)
    assert {:ok, 4} = Capture.recover(worker, c.id)
    assert Capture.ready?(worker, %{c.id => 4})
    assert {:ok, pins} = Episodes.search(reader, %{kind: :decision})
    assert Enum.sort(Enum.map(pins, & &1["entry_id"])) == ["correction", "manual"]
    assert {:ok, [current]} = Episodes.search(reader, %{id: c.key})
    assert {:ok, [row]} = Episodes.fetch(reader, [current])
    assert row["excerpt"] == c.corrected
    assert :ok = Episodes.forget(writer, current["episode_revision"])
    assert :ok = Episodes.prune(writer, %{c.id => 2})
    stop_projection()

    {worker, reader, _writer} = recoverable(c, plans)
    assert {:error, :capture_pending} = Episodes.fetch(reader, [current])
    assert {:ok, 4} = Capture.recover(worker, c.id)
    assert {:error, :stale} = Episodes.fetch(reader, [current])
    assert {:ok, []} = Episodes.search(reader, %{kind: :decision})
    assert {:ok, ^entries} = Store.read(c.store, c.id)
  end

  defp recoverable(c, plans) do
    path = Path.join(c.tmp_dir, "episodes")
    server = start_supervised!({Episodes.Local, scope: c.scope, path: path})

    approve = fn _, entry ->
      case plans[entry.id] do
        nil -> :skip
        :pending -> {:error, :awaiting_approval}
        attrs -> {:keep, attrs, span(entry)}
      end
    end

    writer = history(c, server, nil)
    worker = start_supervised!({Capture, store: c.store, episodes: writer, approve: approve})
    reader = history(c, server, fn -> Capture.ready?(worker, %{c.id => 4}) end)
    {worker, reader, writer}
  end

  defp span(entry), do: %{kind: :decision, excerpt: entry.payload["text"]}

  defp history(c, server, ready) do
    {:ok, grant} =
      Episodes.new(
        backend: {Episodes.Local, server},
        scope: c.scope,
        epoch: "one",
        ready: ready,
        authorize: fn _, _ -> :allow end
      )

    grant
  end

  defp stop_projection do
    stop_supervised!(Capture)
    stop_supervised!(Episodes.Local)
  end
end
