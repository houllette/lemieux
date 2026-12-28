defmodule Lemieux.Extensions.KnowledgeTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.Continuity
  alias Lemieux.Extensions.Knowledge
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir

  defmodule Source do
    def search({parent, rows}, q, limit) do
      send(parent, {:search, q, limit})

      case q do
        "bad" -> raise "private details"
        "slow" -> Process.sleep(60_000)
        "none" -> {:ok, []}
        _ -> {:ok, rows.()}
      end
    end

    def fetch({parent, rows}, keys) do
      send(parent, {:fetch, keys})
      {:ok, Enum.filter(rows.(), &(&1.key in keys))}
    end
  end

  setup {LemieuxTest.SessionFixtures, :runtime}

  setup do
    row = %{key: "chunk-7", document_id: "ops.md", locator: "lines 12-18", excerpt: "Use jitter."}

    opts = [
      source: {Source, {self(), fn -> [row] end}},
      scope: "one",
      epoch: "1",
      authorize: fn _ -> :allow end
    ]

    %{opts: opts, row: row}
  end

  test "a prior grant cannot supply pins under a new scope or policy revision", c do
    {:ok, original} = Knowledge.init(c.opts)
    [search, _] = Knowledge.tools(original)
    assert {:ok, %{"matches" => [row]}} = Knowledge.call(search, %{"query" => "retry"}, %{})

    for override <- [[scope: "two"], [epoch: "2"]] do
      {:ok, current} = Knowledge.init(Keyword.merge(c.opts, override))
      [_, fetch] = Knowledge.tools(current)
      assert {:error, :stale} = Knowledge.call(fetch, Map.take(row, ~w(key revision)), %{})
    end
  end

  test "the session continuity policy leaves independently authorized document results intact",
       c do
    policy = [authorize: fn _ -> {:ok, "conversation", "epoch", nil} end]

    calls = [
      Scripted.tool_call("one", "knowledge_search", %{"query" => "retry"}),
      Scripted.complete("OK")
    ]

    {_, [_, followup]} = run(Map.put(c, :extensions, [{Continuity, policy}]), [], calls)

    assert Enum.any?(
             followup.entries,
             &(&1.type == :tool_result and &1.payload["output"] =~ "Use jitter.")
           )
  end

  test "manual search and pinned fetch only return quoted data, with no automatic search", c do
    {:ok, state} = Knowledge.init(c.opts)
    [search, fetch] = Knowledge.tools(state)
    assert {:ok, data} = Knowledge.call(search, %{"query" => "retry"}, %{})
    assert_received {:search, "retry", 3}

    assert [%{"key" => "chunk-7", "revision" => revision, "locator" => "lines 12-18"}] =
             data["matches"]

    args = %{"key" => "chunk-7", "revision" => revision}
    assert {:ok, %{"passage" => %{"excerpt" => "Use jitter."}}} = Knowledge.call(fetch, args, %{})

    assert {:error, :stale} =
             Knowledge.call(fetch, %{args | "revision" => String.duplicate("0", 64)}, %{})

    assert {:error, :invalid_query} =
             Knowledge.call(search, %{"query" => "x", "collection" => :all}, %{})

    calls = [
      Scripted.tool_call("one", "knowledge_search", %{"query" => "retry"}),
      Scripted.tool_call("two", "knowledge_fetch", args),
      Scripted.complete("OK")
    ]

    {result, [first, _, last]} = run(c, [], calls)
    refute inspect(first.entries) =~ "jitter"

    assert_received {:search, "retry", 3}
    refute_received {:search, _, _}
    assert [a, b] = Enum.filter(result.entries, &(&1.type == :tool_result))
    assert %{"call_id" => "one", "error" => false} = a.payload

    assert %{
             "call_id" => "two",
             "error" => false,
             "structured_content" => %{
               "passage" => %{
                 "key" => "chunk-7",
                 "revision" => ^revision,
                 "excerpt" => "Use jitter."
               }
             }
           } = b.payload

    assert [_, fetched] = Enum.filter(last.entries, &(&1.type == :tool_result))
    assert fetched.payload["call_id"] == "two"
    assert fetched.payload["output"] =~ "Use jitter."
    refute Index.eligible?(a)
    refute Index.eligible?(b)
  end

  @tag capture_log: true
  test "automatic evidence is re-read, verified against dispatch and re-used without ranking twice",
       c do
    {result, [one, two]} =
      run(c, [retrieval: :automatic], [Scripted.stream_timeout(), Scripted.complete("ok")])

    assert one.tools == [] and two.tools == []
    assert_receive {:search, "retry", 3}
    assert_receive {:fetch, ["chunk-7"]}
    assert_receive {:fetch, ["chunk-7"]}
    refute_receive {:search, _, _}, 30
    assert evidence(one) =~ "Use jitter."
    assert evidence(one) =~ "ops.md"
    assert evidence(one) =~ "Cite only passages that support the answer"
    assert evidence(one) == evidence(two)
    assert [first, retry] = receipts(result)
    assert [%{"document_id" => "ops.md", "key" => "chunk-7"}] = first["sources"]
    refute inspect(first) =~ "jitter"
    assert retry["outcome"] == "reused"
    last = result.entries |> Enum.filter(&(&1.type == :request)) |> List.last()
    assert SourceMemory.delivered?(retry, last.payload)
    refute SourceMemory.delivered?(first, last.payload)
  end

  @tag capture_log: true
  test "changing the content or losing the grant between attempts withholds the old text", c do
    for change <- [:edit, :revoke] do
      {:ok, state} = Agent.start_link(fn -> {true, c.row} end)
      source = {Source, {self(), fn -> [Agent.get(state, &elem(&1, 1))] end}}
      auth = fn _ -> if Agent.get(state, &elem(&1, 0)), do: :allow, else: :deny end

      changed = fn _ ->
        Agent.update(state, fn _ -> {change != :revoke, %{c.row | excerpt: "new value"}} end)
        Scripted.stream_timeout()
      end

      {result, [one, two]} =
        run(c, [retrieval: :both, source: source, authorize: auth], [
          changed,
          Scripted.complete("ok")
        ])

      Agent.stop(state)
      assert evidence(one) =~ "Use jitter."
      assert evidence(two) == nil

      assert List.last(receipts(result))["outcome"] ==
               if(change == :edit, do: "stale", else: "unauthorized")
    end
  end

  test "scope, runtime policy, byte budget and availability all bound disclosure", c do
    for {opts, hooks, reason} <- [
          {[authorize: fn _ -> :deny end], [], "unauthorized"},
          {[], [before_tool_call: fn _, _ -> {:deny, "no"} end], "unauthorized"},
          {[max_bytes: 30], [], "over_budget"}
        ] do
      {result, [request]} = run(c, [retrieval: :both] ++ opts, [Scripted.complete("done")], hooks)
      assert evidence(request) == nil
      assert hd(receipts(result))["outcome"] == reason
      # The completed turn has already joined its retrieval worker.
      if reason == "unauthorized", do: refute_received({:search, _, _})
    end

    {:ok, state} = Knowledge.init(c.opts)
    [tool, _] = Knowledge.tools(state)
    assert {:error, :unavailable} = Knowledge.call(tool, %{"query" => "bad"}, %{})
    assert_receive {:search, "bad", _}
    assert {:ok, %{"matches" => []}} = Knowledge.call(tool, %{"query" => "none"}, %{})
    assert_receive {:search, "none", _}

    # Only the blocked search should race the short deadline. Under load an
    # exception in a healthy worker could otherwise be reported as a timeout.
    {:ok, bounded} = Knowledge.init([timeout_ms: 20] ++ c.opts)
    [search, _] = Knowledge.tools(bounded)
    assert {:error, :timeout} = Knowledge.call(search, %{"query" => "slow"}, %{})
  end

  test "a source cannot widen the output schema or return an unbounded or ambiguous batch", c do
    for rows <- [
          Enum.map(1..4, &%{c.row | key: "k#{&1}"}),
          [%{c.row | excerpt: <<255>>}],
          [c.row, c.row],
          [%{c.row | excerpt: String.duplicate("X", 4097)}],
          :oops
        ] do
      opts = Keyword.put(c.opts, :source, {Source, {self(), fn -> rows end}})
      {:ok, state} = Knowledge.init(opts)
      [tool, _] = Knowledge.tools(state)
      assert {:error, :unavailable} = Knowledge.call(tool, %{"query" => "bad batch"}, %{})
    end

    source = {Source, {self(), fn -> [Map.put(c.row, :private, "internal")] end}}
    {:ok, config} = Knowledge.init(Keyword.put(c.opts, :source, source))
    [search, fetch] = Knowledge.tools(config)
    assert {:ok, %{"matches" => [row]}} = Knowledge.call(search, %{"query" => "retry"}, %{})
    assert Enum.sort(Map.keys(row)) == ~w(document_id excerpt key locator revision truncated)

    assert {:ok, %{"passage" => passage}} =
             Knowledge.call(fetch, Map.take(row, ~w(key revision)), %{})

    assert passage == Map.delete(row, "truncated")

    for key <- [:authorize, :source, :scope, :epoch] do
      assert {:error, _} = Knowledge.init(Keyword.delete(c.opts, key))
    end
  end

  test "tool size budgets keep whole citations and mark shortened search results", c do
    text = String.duplicate("é", 400)
    rows = for n <- 1..3, do: %{c.row | key: "k#{n}", excerpt: text}
    source = {Source, {self(), fn -> rows end}}
    opts = Keyword.merge(c.opts, source: source, max_bytes: 900)
    {:ok, config} = Knowledge.init(opts)
    [search, fetch] = Knowledge.tools(config)

    assert {:ok, %{"matches" => [row], "partial" => true} = payload} =
             Knowledge.call(search, %{"query" => "passage"}, %{})

    assert row["key"] == "k1"
    assert row["truncated"] and row["excerpt"] == String.duplicate("é", 320)
    assert byte_size(JSON.encode!(payload)) <= 900
    assert {:error, :over_budget} = Knowledge.call(fetch, Map.take(row, ~w(key revision)), %{})

    assert {:error, :invalid_query} =
             Knowledge.call(fetch, %{"key" => "k1", "revision" => "bad"}, %{})

    assert {:error, _} = Knowledge.Tool.run(search, %{"query" => "passage"}, %{offered?: false})

    for options <- [
          [max_results: 0],
          [max_results: 9],
          [max_bytes: 0],
          [timeout_ms: 10_001],
          [retrieval: :ask],
          [epoch: ""],
          [scope: " "],
          [source: {Enum, nil}]
        ] do
      assert {:error, _} = Knowledge.init(Keyword.merge(c.opts, options))
    end
  end

  test "a revoked grant withholds search results even after the backend has read them", c do
    grant = :atomics.new(1, [])
    auth = fn _ -> if :atomics.get(grant, 1) == 0, do: :allow, else: :deny end

    source =
      {Source,
       {self(),
        fn ->
          :atomics.put(grant, 1, 1)
          [c.row]
        end}}

    {:ok, state} = Knowledge.init(Keyword.merge(c.opts, source: source, authorize: auth))
    [search, _] = Knowledge.tools(state)
    assert {:error, :unauthorized} = Knowledge.call(search, %{"query" => "retry"}, %{})
    assert_receive {:search, "retry", 3}
  end

  test "permission to search alone never supplies a full automatic passage", c do
    authorize = fn
      %{name: "knowledge_search"}, _ -> :allow
      _, _ -> {:deny, "fetch requires approval"}
    end

    {result, [request]} =
      run(c, [retrieval: :both], [Scripted.complete("ok")], before_tool_call: authorize)

    assert evidence(request) == nil
    assert hd(receipts(result))["outcome"] == "unauthorized"
    assert_receive {:search, "retry", 3}
    refute_receive {:fetch, _}, 30
  end

  test "both mode searches the authored task once and never uses retrieved text as a query", c do
    {result, [first, last]} =
      run(c, [retrieval: :both], [
        Scripted.tool_call("look", "knowledge_search", %{"query" => "proof"}),
        Scripted.complete("ok")
      ])

    assert evidence(first) =~ "jitter"
    refute evidence(last)
    assert_receive {:search, "retry", 3}
    assert_receive {:search, "proof", 3}
    refute_receive {:search, _, _}, 30
    assert [initial, subsequent] = receipts(result)
    assert initial["outcome"] == "selected"
    assert subsequent["outcome"] == "unqualified"
  end

  defp evidence(request) do
    Enum.find_value(request.entries, fn e ->
      if e.payload["source"] == "source_memory", do: e.payload["text"]
    end)
  end

  defp receipts(result) do
    for %{type: :extension_state, payload: %{"namespace" => "knowledge", "value" => value}} <-
          result.entries,
        do: value
  end

  defp run(c, opts, turns, hooks \\ []) do
    provider = Scripted.new(turns)

    {:ok, h} =
      Harness.assemble(Harness.new(tools: []), [
        {Knowledge, Keyword.merge(c.opts, opts)} | Map.get(c, :extensions, [])
      ])

    assert {:ok, result} =
             Lemieux.run("retry",
               supervisor: c.runtime,
               store: c.store,
               provider: provider,
               harness: Harness.append_hooks(h, hooks),
               model: "test:scripted",
               system: nil,
               provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
             )

    assert result.stop_reason == :stop
    {result, Scripted.requests(provider)}
  end
end
