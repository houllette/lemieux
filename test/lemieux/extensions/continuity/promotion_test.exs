defmodule Lemieux.Extensions.Continuity.PromotionTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ContinuityFixtures

  alias Lemieux.{Entry, Harness, Memory, Session, Store}
  alias Lemieux.Extensions.Continuity
  alias Lemieux.Memory.{Episodes, Promotion}
  alias Lemieux.Memory.Episodes.Local
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir
  setup :setup_host

  setup c do
    local = start_supervised!({Local, scope: c.scope, path: Path.join(c.tmp_dir, "journal")})

    {:ok, history} =
      Episodes.new(
        backend: {Local, local},
        scope: c.scope,
        epoch: "one",
        authorize: fn _, _ -> :allow end
      )

    {:ok, raw} =
      Memory.new(scope: {:project, "press"}, directory: Path.join(c.tmp_dir, "decisions"))

    owner = Memory.scope(raw)
    binding = Episodes.binding_digest(history)

    consent = fn scope, key, ref ->
      if scope == owner and key == c.key and ref["collection"] == binding, do: :allow, else: :deny
    end

    source = fn origin, id ->
      with {:ok, entries} <- Store.read(c.store, origin),
           %Entry{} = entry <- Enum.find(entries, &(&1.id == id)),
           do: {:ok, entry}
    end

    opts = [
      directory: Path.join(c.tmp_dir, "links"),
      reader: fn -> {:ok, history} end,
      consent: consent,
      source: source
    ]

    {:ok, memory} = Promotion.open(raw, [initialize: true] ++ opts)
    data = Map.merge(c, %{history: history, memory: memory, raw: raw, opts: opts})
    {pin, row} = admit(data, c.original, "first")
    Map.merge(data, %{pin: pin, row: row})
  end

  test "the exact promoted project source supports a real summary only while it remains authorized",
       c do
    echo = "Carry the old dye into production"

    {session, provider} =
      start(c, [Scripted.complete(echo)] ++ answers(3) ++ [Scripted.complete(c.summary)])

    say(session, c.task)
    assert cut(session) == c.summary
    first = hd(Scripted.requests(provider))
    assert [quote] = injected(first)
    assert quote =~ c.row["revision"]
    assert input(List.last(Scripted.requests(provider))) =~ echo
    cuts = for %{type: :compaction, payload: cut} <- Session.snapshot(session).entries, do: cut
    assert [%{"provenance" => %{"sources" => [%{"store" => "project"} = ref]}}] = cuts
    assert ref["entry_id"] == c.row["entry_id"]
    assert ref["scope"] == Memory.scope(c.memory)
    GenServer.stop(session)
    assert :ok = Episodes.forget(c.history, c.pin["episode_revision"])
    {:ok, reopened} = Promotion.open(c.raw, c.opts)
    {resumed, p} = start(%{c | memory: reopened}, answers(6), resume: c.id)
    say(resumed, c.unrelated)
    assert cut(resumed) == "ok"
    say(resumed, c.task)
    requests = Scripted.requests(p)
    assert Enum.at(requests, 4).system =~ "summarising"

    for request <- requests do
      refute input(request) =~ c.original
      refute input(request) =~ echo
      refute input(request) =~ c.summary
    end

    GenServer.stop(resumed)
  end

  test "withdrawal after projection also removes an answer quoting the old decision", c do
    armed = :atomics.new(1, [])

    hook = fn request, _ ->
      if :atomics.get(armed, 1) == 1 do
        :ok = Episodes.forget(c.history, c.pin["episode_revision"])
      end

      {:ok, request}
    end

    base = Harness.append_hooks(Harness.new(tools: []), prepare_next_turn: hook)
    echo = "Place the dye order"
    {session, provider} = start(c, [Scripted.complete(echo)] ++ answers(1), base: base)
    say(session, c.task)
    :atomics.put(armed, 1, 1)
    say(session, c.task)
    [first, last] = Scripted.requests(provider)
    assert input(first) =~ c.original
    refute input(last) =~ c.original
    refute input(last) =~ echo
    GenServer.stop(session)
  end

  test "a new project may cite the same approved source but cannot inherit the first answer", c do
    private_answer = "Private distribution timetable"
    {session, _} = start(c, [Scripted.complete(private_answer)])
    say(session, c.task)
    GenServer.stop(session)

    {:ok, other} =
      Memory.new(scope: {:project, "studio"}, directory: Path.join(c.tmp_dir, "decisions"))

    consent = fn scope, key, ref ->
      if scope == Memory.scope(other) and key == c.key and ref == c.pin, do: :allow, else: :deny
    end

    {:ok, m} = Promotion.open(other, Keyword.merge(c.opts, initialize: true, consent: consent))
    {:ok, review} = Promotion.propose(m, c.key, c.pin)
    assert {:ok, _} = Promotion.approve(m, review)
    {resumed, p} = start(%{c | memory: m}, answers(1), resume: c.id)
    say(resumed, c.task)
    [request] = Scripted.requests(p)
    assert input(request) =~ c.original
    refute input(request) =~ private_answer
    GenServer.stop(resumed)
  end

  @tag capture_log: true
  test "a replacement during backoff cannot join the retry or revive a dependent answer", c do
    parent = self()

    retry = fn _ ->
      {_, row} = admit(c, c.corrected, "replacement")
      send(parent, {:replaced, row})
      Scripted.stream_timeout()
    end

    echo = "Order an amber batch"

    {session, p} =
      start(c, [Scripted.complete(echo), retry] ++ answers(3),
        provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
      )

    say(session, c.task)
    say(session, c.task)
    assert_receive {:replaced, row}
    [_, attempt, again] = Scripted.requests(p)
    assert input(attempt) =~ echo
    assert input(attempt) =~ c.original
    refute input(again) =~ echo
    refute input(again) =~ c.original
    refute input(again) =~ c.corrected
    say(session, c.task)
    assert input(List.last(Scripted.requests(p))) =~ c.corrected
    assert :ok = Memory.forget(c.memory, c.key, row["entry_id"])
    assert :ok = Memory.prune(c.memory)
    say(session, c.task)
    final = List.last(Scripted.requests(p))
    refute input(final) =~ c.original
    refute input(final) =~ c.corrected
    refute input(final) =~ echo
    GenServer.stop(session)
  end

  defp admit(c, text, id) do
    e = Entry.new(:user, %{"text" => text})
    :ok = Store.append(c.store, id, [e])
    {:ok, _} = Episodes.put(c.history, %{id: id}, [{id, e, %{kind: :decision, excerpt: text}}])
    {:ok, [pin]} = Episodes.search(c.history, %{id: id})
    {:ok, p} = Promotion.propose(c.memory, c.key, pin)
    {:ok, row} = Promotion.approve(c.memory, p)
    {pin, row}
  end

  defp start(c, turns, opts \\ []) do
    project = [mode: :project, memory: c.memory, recall_keys: [c.key], access: :read_only]

    policy = [
      authorize: fn _ -> {:ok, c.scope, "one", nil} end,
      agent_memory: project,
      timeout_ms: 5000
    ]

    open(c, turns, [extensions: [{Continuity, policy}]] ++ opts)
  end
end
