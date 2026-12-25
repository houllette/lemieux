defmodule Lemieux.Memory.SearchTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Embeddings, Entry, Memory}

  setup do
    opts = [backend: LemieuxTest.MemoryBackend.start!(), scope: {:project, "app"}]
    {:ok, m} = Memory.new(opts)
    old = save(m, "queue.delay", "Retry with amber")
    current = save(m, "queue.delay", "Retry with jitter", old["entry_id"])
    other = save(m, "output.format", "Press exports use quartz")
    save(m, "hidden", "Retry with forbidden")

    policy = fn
      :recall, "hidden", _ -> :deny
      _, _, _ -> :allow
    end

    {:ok, reader} = Memory.new(opts ++ [access: :read_only, authorize: policy])
    %{writer: m, reader: reader, current: current, other: other}
  end

  test "rank only readable current records with deterministic ties and literal priority", c do
    assert {:ok, [row]} = search(c.reader, "QUEUE.delay")
    assert row == c.current
    assert {:ok, [row]} = search(c.reader, "What is the retry delay?")
    assert row == c.current
    assert {:ok, []} = search(c.reader, "forbidden amber")
    assert {:ok, []} = search(c.reader, "the and a")
    assert {:ok, [first, second]} = search(c.reader, "quartz jitter")
    assert [first, second] == [c.other, c.current]
    assert {:ok, [^first]} = search(c.reader, "quartz jitter", limit: 1)
    assert :ok = Memory.forget(c.writer, "queue.delay", row["entry_id"])
    assert {:ok, []} = search(c.reader, "retry")
  end

  test "validates query and bounds before invoking a callback", c do
    for q <- [" ", <<255>>, String.duplicate("a", 1025), nil, :atom] do
      assert {:error, :invalid_query} = Memory.search(c.reader, q)
    end

    for options <- [
          [limit: 9],
          [min_score: -1],
          [timeout_ms: 0],
          [embedder: :guess],
          [typo: true]
        ] do
      assert {:error, :invalid_query} = Memory.search(c.reader, "export", options)
    end
  end

  test "separates query and document intent and checks grants before embedding", c do
    parent = self()

    embedder =
      Embeddings.new("test", fn
        :query, [text] ->
          send(parent, {:query, text})
          {:ok, [[1, 0]]}

        :document, texts ->
          send(parent, {:docs, texts})
          {:ok, [[0, 1], [2, 0]]}
      end)

    assert {:ok, [row]} = search(c.reader, "space out attempts", embedder: embedder)
    assert row == c.current
    assert_receive {:query, "space out attempts"}

    assert_receive {:docs,
                    ["output.format Press exports use quartz", "queue.delay Retry with jitter"]}

    assert {:ok, [^row]} = search(c.reader, "queue.delay", embedder: embedder)
    refute_received {:query, _}
    refute_received {:docs, _}
  end

  test "a keyed correction during query encoding prevents stale excerpt disclosure", c do
    owner = self()

    encoder =
      Embeddings.new("fixture", fn
        :query, _ ->
          save(c.writer, "queue.delay", "Changed", c.current["entry_id"])
          {:ok, [[1, 0]]}

        :document, _ ->
          send(owner, :exposed)
      end)

    assert {:error, :stale} = search(c.reader, "delay", embedder: encoder)
    refute_received :exposed
  end

  test "rechecks revisions after a correction during ranking", c do
    embedder =
      Embeddings.new("test", fn
        :query, _ ->
          {:ok, [[1, 0]]}

        :document, _ ->
          save(c.writer, "queue.delay", "Changed", c.current["entry_id"])
          {:ok, [[0, 1], [1, 0]]}
      end)

    assert {:error, :stale} = search(c.reader, "delay", embedder: embedder)
  end

  test "malformed or mismatched vectors fail closed", c do
    for bad <- [[], [[0, 0]], [[1], [2]], [[1, "bogus"]], [[1.0e100]], [[1 | 0]]] do
      embedder = Embeddings.new("bad", fn _, _ -> {:ok, bad} end)
      assert {:error, :unavailable} = search(c.reader, "retry", embedder: embedder)
    end

    wrong =
      Embeddings.new("wrong", fn
        :query, _ -> {:ok, [[1]]}
        :document, _ -> {:ok, [[0, 1], [1, 0]]}
      end)

    assert {:error, :unavailable} = search(c.reader, "a", embedder: wrong)
  end

  test "the search deadline stops the worker waiting on the query vector", c do
    owner = self()

    slow =
      Embeddings.new("slow", fn :query, _ ->
        send(owner, {:encoding, self()})
        Process.sleep(:timer.minutes(1))
      end)

    assert {:error, :timeout} = Memory.search(c.reader, "retry", embedder: slow)
    assert_received {:encoding, worker}
    refute Process.alive?(worker)
  end

  test "unicode normalization preserves matches across composed and decomposed characters", c do
    assert Memory.search_terms("What is the E\u0301quipe 東京 format?") == [
             "équipe",
             "東京",
             "format"
           ]

    row = save(c.writer, "rules", "Équipe 東京")
    assert {:ok, [^row]} = search(c.reader, "e\u0301quipe")
    assert {:ok, [^row]} = search(c.reader, "東京")
  end

  # Ranking and disclosure checks have no latency requirement. The held
  # encoder above exercises the actual default deadline and worker cleanup.
  defp search(reader, query, opts \\ []) do
    Memory.search(reader, query, Keyword.put_new(opts, :timeout_ms, 5_000))
  end

  defp save(m, key, text, prior \\ nil) do
    source = Entry.new(:user, %{"text" => text})

    {:ok, row} =
      Memory.record(m, {"writer", source}, %{key: key, excerpt: text, previous_entry_id: prior})

    row
  end
end
