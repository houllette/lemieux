defmodule Lemieux.Extensions.Continuity.RelationshipsTest do
  use ExUnit.Case, async: true
  import LemieuxTest.ContinuityFixtures

  alias Lemieux.{Entry, Harness, Memory, Session}
  alias Lemieux.Extensions.{AgentMemory, Continuity, SourceMemory}
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted

  @query %{subject: "Queue", relation: :lineage}
  setup :setup_memory_host

  setup c do
    server = start_supervised!({Episodes.Local, scope: c.scope})

    {:ok, grant} =
      Episodes.new(
        backend: {Episodes.Local, server},
        scope: c.scope,
        epoch: "v1",
        authorize: fn _, _ -> :allow end
      )

    source = Entry.new(:user, %{"text" => c.corrected})

    {:ok, rev} =
      Episodes.put(grant, %{id: "current"}, [
        {"writer", source, %{kind: :decision, excerpt: c.corrected}}
      ])

    {:ok, [pin]} = Episodes.search(grant, %{id: "current"})
    pair = Map.take(pin, ~w(key revision))
    %{history: grant, pin: pin, pair: pair, version: rev}
  end

  # Emulate the previous package. The new adapter doesn't export apply/2.
  defmodule Elixir.RelationsMemory do
    def apply(harness, _), do: harness
  end

  test "a legacy injector cannot be stacked in either order, including separate assemblies" do
    for spec <- [
          {Continuity, authorize: fn id -> {:ok, id, "v1", nil} end},
          {AgentMemory, mode: :session}
        ],
        [first, last] <- [[spec, RelationsMemory], [RelationsMemory, spec]] do
      assert {:ok, first} = Harness.assemble(Harness.new(), [first])
      assert {:error, {_, {:incompatible_extension, _}}} = Harness.assemble(first, [last])
    end
  end

  test "a relationship lookup gets a narrow query and cannot supply its own quote or stale revision",
       c do
    callback = fn grant, query ->
      assert grant.scope == c.scope
      assert query == @query
      {:ok, [c.pair]}
    end

    assert {:ok, [pin]} = Episodes.search(c.history, @query, relationships: callback)
    assert pin == c.pin
    refute Map.has_key?(pin, "excerpt")

    for bad <- [
          Map.put(c.pair, "excerpt", "injected"),
          Map.put(c.pair, "revision", String.duplicate("1", 64)),
          %{},
          c.pin
        ] do
      assert {:error, _} =
               Episodes.search(c.history, @query, relationships: fn _, _ -> {:ok, [bad]} end)
    end

    assert :ok = Episodes.forget(c.history, c.version)
    assert {:error, :stale} = Episodes.search(c.history, @query, relationships: callback)
  end

  test "invalid queries and narrower grants refuse disclosure before invoking the source", c do
    owner = self()

    callback = fn _, _ ->
      send(owner, :exposed)
      {:ok, []}
    end

    for q <- [
          Map.put(@query, :tags, ["x"]),
          Map.put(@query, :hops, 0),
          Map.put(@query, :text, "secret"),
          %{@query | relation: :arbitrary},
          %{@query | subject: ""}
        ] do
      assert {:error, :invalid_query} = Episodes.search(c.history, q, relationships: callback)
    end

    assert {:error, _} = Episodes.search(c.history, @query)

    for action <- [:fetch, :search] do
      grant = %{
        c.history
        | authorize: fn operation, _ -> if operation == action, do: :deny, else: :allow end
      }

      assert {:error, :unauthorized} = Episodes.search(grant, @query, relationships: callback)
    end

    assert {:error, :capture_pending} =
             Episodes.search(%{c.history | ready: fn -> false end}, @query,
               relationships: callback
             )

    refute_received :exposed
  end

  test "one planner owns delivery and the budget, including a withdrawal on the next turn", c do
    callback = fn _, @query -> {:ok, [c.pair]} end

    {reader, provider} =
      start(c, [Scripted.complete(c.corrected), Scripted.complete("ok")], callback)

    say(reader, c.task)
    [request] = Scripted.requests(provider)
    assert [quote] = injected(request)
    assert quote =~ c.corrected

    assert {:ok, %{"via" => "graph", "request_id" => id}} =
             SourceMemory.receipt(reader, "continuity.recall")

    assert {:ok, %{"delivered" => true}} = Memory.receipt(reader, id, "continuity.recall")
    assert {:ok, nil} = SourceMemory.receipt(reader, "relations.memory")
    assert :ok = Episodes.forget(c.history, c.version)
    say(reader, c.task)
    refute input(List.last(Scripted.requests(provider))) =~ c.corrected
  end

  test "a generation change between selection and read or a short budget adds no evidence", c do
    {:ok, n} = Agent.start_link(fn -> 0 end)

    callback = fn _, _ ->
      if Agent.get_and_update(n, &{&1, &1 + 1}) == 0,
        do: {:ok, [c.pair]},
        else: {:error, :capture_pending}
    end

    {session, p} = start(c, answers(1), callback)
    say(session, c.task)
    assert injected(hd(Scripted.requests(p))) == []

    {session, p} =
      start(%{c | id: "tight"}, answers(1), fn _, _ -> {:ok, [c.pair]} end, max_bytes: 8)

    say(session, c.task)
    assert injected(hd(Scripted.requests(p))) == []

    assert {:ok, %{"outcome" => "over_budget"}} =
             SourceMemory.receipt(session, "continuity.recall")
  end

  test "explicit relationship search returns references only and fetch uses current authority",
       c do
    script = [
      Scripted.tool_call("lookup", "episode_search", %{
        "relation" => "lineage",
        "subject" => "Queue"
      }),
      Scripted.tool_call("fetch", "episode_fetch", c.pair),
      Scripted.complete("ok")
    ]

    {reader, p} = start(c, script, fn _, @query -> {:ok, [c.pair]} end, focus: nil, mode: :tool)
    say(reader, "Find the change")
    [first, second, last] = Scripted.requests(p)
    refute input(first) =~ c.corrected
    refute input(second) =~ c.corrected
    assert input(second) =~ c.pair["revision"]
    assert input(last) =~ c.corrected
    assert Enum.all?(Scripted.requests(p), &(injected(&1) == []))
    assert Enum.count(Session.snapshot(reader).entries, &(&1.type == :tool_result)) == 2
  end

  test "typed graph lookups never enter the configured text ranker", c do
    owner = self()
    routes = [:current, :lineage, :dependencies, :impact]

    calls =
      for relation <- routes do
        name = Atom.to_string(relation)
        Scripted.tool_call(name, "episode_search", %{"subject" => "Queue", "relation" => name})
      end

    callback = fn _, route ->
      send(owner, {:route, route})
      {:ok, [c.pair]}
    end

    episodes = [
      mode: :tool,
      reader: fn _ -> {:ok, c.history} end,
      indexed_search: fn _, _, _ ->
        send(owner, :unexpected_text_search)
        {:ok, [], nil}
      end,
      search_timeout_ms: 1000,
      relationships: callback
    ]

    {reader, p} = start(c, calls ++ answers(1), callback, focus: nil, episodes: episodes)
    say(reader, "Review the approved graph routes")

    for relation <- routes do
      assert_received {:route, %{subject: "Queue", relation: ^relation}}
    end

    refute_received :unexpected_text_search
    assert length(Scripted.requests(p)) == 5
    assert input(List.last(Scripted.requests(p))) =~ c.pair["revision"]
    refute input(List.last(Scripted.requests(p))) =~ c.corrected
  end

  @tag capture_log: true
  test "a retry cannot traverse an edge the host removed or substitute a new route", c do
    control = start_supervised!({Agent, fn -> true end})
    entry = Entry.new(:user, %{"text" => c.other_constraint})

    {:ok, _} =
      Episodes.put(c.history, %{id: "other"}, [
        {"elsewhere", entry, %{kind: :decision, excerpt: c.other_constraint}}
      ])

    {:ok, [alternate]} = Episodes.search(c.history, %{id: "other"})

    callback = fn _, @query ->
      if Agent.get(control, & &1),
        do: {:ok, [c.pair]},
        else: {:ok, [Map.take(alternate, ~w(key revision))]}
    end

    expire = fn _ ->
      Agent.update(control, fn _ -> false end)
      Scripted.stream_timeout()
    end

    {session, p} = start(c, [expire, Scripted.complete("ok")], callback)
    say(session, c.task)
    [first, retry] = Scripted.requests(p)
    assert [quote] = injected(first)
    assert quote =~ c.corrected
    assert injected(retry) == []
    refute input(retry) =~ c.other_constraint
    assert {:ok, %{"outcome" => "stale"}} = SourceMemory.receipt(session, "continuity.recall")
  end

  defp start(c, script, callback, opts \\ []) do
    {mode, opts} = Keyword.pop(opts, :mode, :both)

    options =
      Keyword.merge(
        [
          authorize: fn id -> {:ok, id, "v1", nil} end,
          timeout_ms: 5_000,
          focus: fn _, _ -> {:episodes, @query} end,
          episodes: [mode: mode, reader: fn _ -> {:ok, c.history} end, relationships: callback]
        ],
        opts
      )

    open(c, script,
      extensions: [{Continuity, options}],
      provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
    )
  end
end
