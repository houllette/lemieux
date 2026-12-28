defmodule Lemieux.CLI.ProjectMemory.RankingTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ProjectSearchFixtures

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Index, Search}
  alias Lemieux.Conversation.Command.AgentMemory
  alias Lemieux.Embeddings
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Query

  @moduletag :tmp_dir
  setup :setup_search

  test "a semantic winner in either store beats a weaker result in the other with one query", c do
    seed(c, 2, 2)
    encoder = dense(c)
    assert {:ok, 4} = Index.reconcile(encoder)

    for {text, expected} <- [{"printing color", "@item-1"}, {"sheet dimensions", "rule.1"}] do
      assert {:ok, [%{"key" => ^expected} | _], nil} = Search.project(encoder, text, :interactive)
      assert_received {:query, [^text]}
      refute_received {:query, _}
    end
  end

  test "a literal key bypasses encoding and a reviewed rename locates only the current quote",
       c do
    seed(c, 2, 2)
    {:ok, [old]} = Episodes.search(c.grant, %{id: "item-1"})
    name = "Legacy.decode/2"
    attrs = %{id: "item-1", supersedes: [old["episode_revision"]]}
    text = "Use Packet.unpack/2 to open a frame."
    {:ok, current} = Episodes.put(c.grant, attrs, [source(text, 3)])
    {:ok, _} = Episodes.summarize(c.grant, current, %{text: name, generator: "operator-alias-v1"})
    encoder = dense(c)
    assert {:ok, 4} = Index.reconcile(encoder)
    assert {:ok, [%{"key" => "rule.1"} | _], nil} = Search.project(encoder, "RULE.1", :operator)
    refute_received {:query, _}

    assert {:ok, [%{"excerpt" => ^text, "episode_revision" => ^current} | _] = rows, nil} =
             Search.project(encoder, name, :interactive)

    refute inspect(rows) =~ name
    refute inspect(rows) =~ "quartz"
    assert_received {:query, [^name]}
    assert :ok = Episodes.forget(c.grant, current)
    assert {:ok, 3} = Index.reconcile(encoder)
    assert {:ok, [], nil} = Search.project(encoder, name, :interactive)
  end

  test "a close vector cannot substitute an incompatible overload, path, job or number", c do
    for {n, text} <- [
          {1, "Decode frames with decode/2 from lib/jobs/parser.ex for job 17."},
          {2, "Decode frames with decode/3 from lib/core/parser.ex for job 18 with 17 retries."}
        ] do
      {:ok, _} = Episodes.put(c.grant, %{id: "row-#{n}"}, [source(text, n)])
    end

    {:ok, _} = Storage.set({:project, c.dir}, "near", "Job 18 uses decode/3 with 17 retries.")
    encoder = dense(c)
    assert {:ok, 3} = Index.reconcile(encoder)

    for query <- ["decode/2", "lib/jobs/parser.ex", "job 17", "job #17"] do
      assert {:ok, [%{"key" => "@row-1"}], nil} = Search.project(encoder, query, :interactive)
    end

    for query <- ["decode/4", "lib/web/parser.ex", "job 19", "19 retries"] do
      assert {:ok, [], nil} = Search.project(encoder, query, :interactive)
    end
  end

  test "a competing decision vetoes an uncontested result before truncation", c do
    {:ok, _} = Storage.set({:project, c.dir}, "blue", "Use blue for press exports.")
    {:ok, _} = Episodes.put(c.grant, %{id: "red"}, [source("Use red for press exports.")])
    assert {:ok, 2} = Index.reconcile(c.encoder)
    {r, q} = request(c.encoder, "press exports")
    assert {:ok, %{outcome: :conflict, pins: pins} = selected} = Search.select(r, q)
    assert length(pins) == 2
    refute Enum.any?(pins, &Map.has_key?(&1, "excerpt"))
    assert {:ok, rows, nil} = Search.fetch(r, selected)
    assert Enum.sort(Enum.map(rows, & &1["key"])) == ["@red", "blue"]

    assert {:ok, %{outcome: :conflict, pins: [_]}} =
             Search.select(%{r | limit: 1}, %{q | limit: 1})
  end

  test "a saved copy of a captured source is one result, not a conflict", c do
    text = "Use quartz for press exports."
    {origin, entry, _, _} = event = source(text)
    {:ok, _} = Episodes.put(c.grant, %{id: "old"}, [event])
    {:ok, _} = Storage.put({:project, c.dir}, origin, entry, "copy", text)
    {:ok, _} = Storage.put({:project, c.dir}, origin, entry, "another", text)
    assert {:ok, 3} = Index.reconcile(c.encoder)
    {r, q} = request(c.encoder, "press exports")
    assert {:ok, %{outcome: :ranked, pins: [_]} = selected} = Search.select(r, q)
    assert {:ok, [%{"excerpt" => ^text}], nil} = Search.fetch(r, selected)
  end

  test "the authorized, filtered history wins even when fresher rows fill a page", c do
    seed(c, 20, 1)
    encoder = dense(c)
    assert {:ok, 21} = Index.reconcile(encoder)
    {:ok, reader} = ProjectMemory.grant(c.policy, :read, true)
    reader = %{reader | max_results: 1}
    filters = %{text: "printing color", task: "job-1", tags: ["tag-1"], kind: :decision}
    assert {:ok, [%{"episode_id" => "item-1"}], nil} = Search.history(encoder, reader, filters)
    assert_received {:query, _}

    denied = %{
      reader
      | authorize: fn
          :read, %{"session_id" => "origin-1"} -> :deny
          action, pin -> reader.authorize.(action, pin)
        end
    }

    assert {:ok, [], nil} = Search.history(encoder, denied, filters)

    assert {:ok, [], nil} =
             Search.history(encoder, reader, Map.put(filters, :from, 1_800_000_000))

    refute_received {:query, _}
  end

  test "one incidental word cannot outvote a clear paraphrase", c do
    target = "Delay transient deployment retries by thirty seconds."
    text = "How long to wait before another attempt after a failed deploy?"
    {:ok, _} = Episodes.put(c.grant, %{id: "retry"}, [source(target)])
    {:ok, _} = Storage.set({:project, c.dir}, "unrelated", "Remove backups after midnight.")

    embedder =
      Embeddings.new("meaning", fn _, texts ->
        {:ok, Enum.map(texts, &if(&1 in [text, target], do: [1, 0], else: [1, 1]))}
      end)

    encoder = %{c.encoder | embedder: embedder}
    assert {:ok, 2} = Index.reconcile(encoder)
    assert {:ok, [%{"key" => "@retry"} | _], nil} = Search.project(encoder, text, :interactive)
  end

  test "an unavailable index cannot duplicate one source under two names", c do
    text = "Use quartz for press exports."
    {origin, entry, _, _} = event = source(text)
    {:ok, _} = Episodes.put(c.grant, %{id: "old"}, [event])
    {:ok, _} = Storage.put({:project, c.dir}, origin, entry, "copy", text)

    assert {:ok, [%{"entry_id" => id}], :indexing} =
             Search.project(c.encoder, "quartz", :interactive)

    assert id == entry.id
    refute_received {:query, _}
  end

  test "only selected, eligible pins can be expanded and no ranker can exceed the limit", c do
    assert {:ok, 4} = seed_index(c, 3, 1)
    {r, _} = request(c.encoder, "printing color")
    {:ok, q} = Query.new(%{text: "printing color", task: "job-1"}, [], r.limit)
    {:ok, [other]} = Episodes.search(c.grant, %{id: "item-3"})
    assert {:ok, %{pins: [pin]} = selection} = Search.select(%{r | memory: nil}, q)

    assert {:error, :invalid_evidence} =
             Search.fetch(r, %{selection | pins: [other]})

    assert {:error, :invalid_evidence} =
             Search.fetch(r, %{selection | pins: [Map.put(pin, "excerpt", "unverified")]})

    assert {:error, :invalid_evidence} =
             Search.fetch(r, %{selection | pins: List.duplicate(pin, 9)})
  end

  test "readers from another project cannot use either indexed or fallback search", c do
    seed(c, 1, 1)
    other = LemieuxTest.Paths.new_directory!(c.tmp_dir, "second")
    foreign = setup_search(%{tmp_dir: other})
    seed(foreign, 1, 1)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    grant = ProjectMemory.decisions(foreign.policy)
    assert {:error, :unauthorized} = Search.keys(c.encoder, grant, "letter")
    assert {:error, :unauthorized} = Search.history(c.encoder, foreign.grant, %{text: "quartz"})
    refute_received {:query, _}
  end

  test "the entire alias must remain authorized, including sources outside the shortlist", c do
    {:ok, revision} =
      Episodes.put(c.grant, %{id: "parse"}, [
        source("Read unknown fields.", 1),
        source("Skip unsupported types.", 2)
      ])

    alias_text = "Parser.read/3"

    {:ok, _} =
      Episodes.summarize(c.grant, revision, %{text: alias_text, generator: "operator-alias-v1"})

    assert {:ok, 2} = Index.reconcile(c.encoder)
    {:ok, grant} = ProjectMemory.grant(c.policy, :read, true)
    assert {:ok, [_, _], nil} = Search.history(c.encoder, grant, %{text: alias_text})

    narrow = %{
      grant
      | authorize: fn
          :read, %{"offset" => 1} -> :deny
          action, pin -> grant.authorize.(action, pin)
        end
    }

    assert {:ok, [], nil} = Search.history(c.encoder, narrow, %{text: alias_text})
  end

  test "operator and interactive searches expand verified history in the same order", c do
    seed(c, 3, 2)
    encoder = dense(c)
    assert {:ok, 5} = Index.reconcile(encoder)
    action = {:agent_memory_search, "project", "printing color"}

    [interactive, operator] =
      for caller <- [:interactive, :operator] do
        configured = AgentMemory.configured(action, encoder, caller)
        assert {:ok, json} = AgentMemory.manage({:project, c.dir}, configured, :json)

        rows = JSON.decode!(json)
        assert [%{"key" => "@item-1", "excerpt" => "Use quartz for press exports."}, _ | _] = rows
        assert_received {:query, ["printing color"]}
        refute_received {:query, _}
        Enum.map(rows, &Map.take(&1, ["key", "entry_id", "episode_revision"]))
      end

    assert interactive == operator
  end

  test "a revoked history reader invalidates semantic and lexical candidates mid-query", c do
    assert {:ok, 3} = seed_index(c, 2, 1)
    {:ok, base} = ProjectMemory.grant(c.policy, :read, true)
    access = :atomics.new(1, [])

    grant = %{
      base
      | authorize: fn
          :read, %{"episode_id" => "item-1"} ->
            if :atomics.get(access, 1) == 0, do: :allow, else: :deny

          action, pin ->
            base.authorize.(action, pin)
        end
    }

    revoke =
      Embeddings.new(c.encoder.embedder.id, fn :query, ["quartz"] ->
        :atomics.put(access, 1, 1)
        {:ok, [[1, 0, 0]]}
      end)

    assert {:ok, [], :stale} =
             Search.history(%{c.encoder | embedder: revoke}, grant, %{text: "quartz"})

    assert :atomics.get(access, 1) == 1
  end

  test "a query's excluded origin is removed before surfaces compete", c do
    seed(c, 3, 1)
    encoder = dense(c)
    assert {:ok, 4} = Index.reconcile(encoder)
    {r, _} = request(encoder, "printing color")
    {:ok, q} = Query.new(r.filters, [exclude_origin: "origin-1"], r.limit)
    assert {:ok, %{pins: pins}} = Search.select(r, q)
    assert length(pins) == 3
    refute Enum.any?(pins, &(&1["session_id"] == "origin-1"))
  end

  test "joint ranking honors key grants and never guesses episode metadata for a key", c do
    seed(c, 3, 2)
    encoder = dense(c)
    assert {:ok, 5} = Index.reconcile(encoder)
    {r, q} = request(encoder, "sheet dimensions")

    restricted = %{
      r.memory
      | authorize: fn
          :recall, "rule.1", _ -> :deny
          _, _, _ -> :allow
        end
    }

    assert {:ok, %{pins: pins}} = Search.select(%{r | memory: restricted}, q)
    assert length(pins) == 4
    refute Enum.any?(pins, &(&1["key"] == "rule.1"))

    for filters <- [%{task: "job-2"}, %{tags: ["tag-2"]}, %{id: "item-2"}] do
      {:ok, filter} = Query.new(Map.merge(r.filters, filters), [], r.limit)
      assert {:ok, %{pins: [%{"episode_id" => "item-2"}]}} = Search.select(r, filter)
    end

    {:ok, old} = Query.new(Map.put(r.filters, :to, 1_735_689_610), [], r.limit)
    assert {:ok, %{pins: pins}} = Search.select(r, old)
    assert length(pins) == 3
    assert Enum.all?(pins, &(&1["kind"] == "episode"))
  end

  defp request(encoder, text) do
    {:ok, r} = Search.request(encoder, text, :interactive)
    {:ok, q} = Query.new(r.filters, [], r.limit)
    {r, q}
  end

  defp dense(c) do
    owner = self()

    embedder =
      Embeddings.new("dense", fn intent, texts ->
        send(owner, {intent, texts})
        {:ok, Enum.map(texts, &[10 | vector(&1)])}
      end)

    %{c.encoder | embedder: embedder}
  end

  test "plain project search shows a shared quote once and preserves distinct originals", c do
    text = "Use quartz for press exports."
    {origin, entry, _, _} = event = source(text)
    {:ok, _} = Episodes.put(c.grant, %{id: "origin"}, [event])
    {:ok, _} = Storage.put({:project, c.dir}, origin, entry, "copy", text)
    {_, other, _, _} = second_event = source(text, 2)
    {:ok, _} = Episodes.put(c.grant, %{id: "other"}, [second_event])

    action = {:agent_memory_search, "project", "quartz"}
    assert {:ok, json} = AgentMemory.manage({:project, c.dir}, action, :json)
    assert [first, second] = JSON.decode!(json)
    assert first["key"] == "copy"
    assert first["entry_id"] == entry.id
    assert second["key"] == "@other"
    assert second["entry_id"] == other.id
    refute second["entry_id"] == entry.id
    assert first["excerpt"] == text
    assert second["excerpt"] == text
    refute_received {:query, _}
  end
end
