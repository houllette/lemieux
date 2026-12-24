defmodule Lemieux.Memory.Episodes.SemanticTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Embeddings, Entry}
  alias Lemieux.Memory.Episodes

  setup do
    server = start_supervised!({Episodes.Local, scope: "repo"})

    {:ok, grant} =
      Episodes.new(
        scope: "repo",
        epoch: "one",
        backend: {Episodes.Local, server},
        authorize: fn
          :read, %{"episode_id" => "hidden"} -> :deny
          _, _ -> :allow
        end
      )

    owner = self()

    encoder =
      Embeddings.new("fixture-r1", fn
        :query, [text] ->
          send(owner, {:query, text})
          {:ok, [[1, 0]]}

        :document, docs ->
          send(owner, {:docs, docs})
          {:ok, Enum.map(docs, &vector/1)}
      end)

    old = put(grant, "store", "previous database", "service")
    current = put(grant, "store", "Persist to SQLite.", "service", [old])
    {:ok, _} = Episodes.summarize(grant, current, %{text: "private alias", generator: "operator"})
    put(grant, "lease", "Refresh the lease.", "service")
    put(grant, "other", "Keep other database.", "billing")
    put(grant, "hidden", "hidden database", "service")
    deleted = put(grant, "deleted", "deleted database", "service")
    :ok = Episodes.forget(grant, deleted)
    %{history: grant, encoder: encoder, revision: current}
  end

  defp vector("Persist to SQLite."), do: [2, 0]
  defp vector(_), do: [0, 1]

  defp put(grant, id, text, task, previous \\ []) do
    time = if task == "bulk", do: ~U[2026-12-02 12:00:00Z], else: ~U[2026-12-01 12:00:00Z]
    entry = Entry.new(:user, %{"text" => text}, at: time)
    attrs = %{id: id, task: task, supersedes: previous}
    {:ok, revision} = Episodes.put(grant, attrs, [{id, entry, %{kind: :decision, excerpt: text}}])
    revision
  end

  test "merge words and meaning on explicit search only, with approved excerpts under all filters",
       c do
    q = %{text: "lease records", task: "service"}
    assert {:ok, [%{"episode_id" => "lease"}]} = Episodes.search(c.history, q)
    assert {:ok, [literal, semantic]} = Episodes.search(c.history, q, embedder: c.encoder)
    assert literal["episode_id"] == "lease"
    assert semantic["episode_id"] == "store"
    refute Map.has_key?(semantic, "excerpt")
    assert_received {:query, "lease records"}
    assert_received {:docs, docs}
    assert Enum.sort(docs) == ["Persist to SQLite.", "Refresh the lease."]
    assert {:ok, [%{"excerpt" => "Persist to SQLite."}]} = Episodes.fetch(c.history, [semantic])

    assert {:ok, [^semantic]} =
             Episodes.search(c.history, %{text: "storage engine"}, embedder: c.encoder, limit: 1)

    assert :ok = Episodes.forget(c.history, c.revision)
    assert {:error, :stale} = Episodes.fetch(c.history, [semantic])
    assert {:ok, []} = Episodes.search(c.history, %{text: "storage engine"}, embedder: c.encoder)
  end

  test "automatic, non-text, malformed, pending, denied and empty searches disclose nothing", c do
    text = %{text: "storage engine"}
    assert {:ok, []} = Episodes.search(c.history, text, embedder: c.encoder, mode: :automatic)
    assert {:ok, [lease]} = Episodes.search(c.history, %{id: "lease"}, embedder: c.encoder)

    assert {:ok, []} =
             Episodes.search(c.history, %{text: "storage", task: "missing"}, embedder: c.encoder)

    for opts <- [
          [embedder: true],
          [embedder: c.encoder, timeout_ms: 0],
          [embedder: c.encoder, timeout_ms: 10_001]
        ] do
      assert {:error, :invalid_query} = Episodes.search(c.history, text, opts)
    end

    assert {:error, :capture_pending} =
             Episodes.search(%{c.history | ready: fn -> false end}, text, embedder: c.encoder)

    # Losing access to the encoder should still allow a plain word hit.
    for {op, expected} <- [
          embed: {:ok, [lease]},
          fetch: {:ok, [lease]},
          search: {:error, :unauthorized},
          read: {:ok, []}
        ] do
      grant = %{
        c.history
        | authorize: fn action, _ -> if action == op, do: :deny, else: :allow end
      }

      assert Episodes.search(grant, %{text: "lease"}, embedder: c.encoder) == expected
    end

    refute_received {:query, _}
    refute_received {:docs, _}
  end

  test "an unavailable, incomplete or stalled encoder falls back to current word matches", c do
    owner = self()
    q = %{text: "private alias"}
    assert {:ok, [_] = refs} = Episodes.search(c.history, q)

    for fail <- [
          fn -> {:error, :offline} end,
          fn -> {:ok, []} end,
          fn -> exit(:closed) end,
          fn -> Process.sleep(:timer.minutes(1)) end
        ] do
      encoder =
        Embeddings.new("broken", fn :query, ["private alias"] ->
          send(owner, {:attempted, self()})
          fail.()
        end)

      assert {:ok, ^refs} = Episodes.search(c.history, q, embedder: encoder)
      assert_received {:attempted, worker}
      refute Process.alive?(worker)
    end
  end

  test "revocation while encoding a query blocks even the first document disclosure", c do
    owner = self()

    encoder =
      Embeddings.new("test", fn
        :query, _ ->
          :ok = Episodes.forget(c.history, c.revision)
          {:ok, [[1, 0]]}

        :document, _ ->
          send(owner, :exposed)
      end)

    assert {:error, :stale} =
             Episodes.search(c.history, %{text: "storage engine"}, embedder: encoder)

    refute_received :exposed
  end

  test "a fresh encoder gets a bounded recent set and a new epoch never reuses the old references",
       c do
    for n <- 1..132 do
      put(c.history, "entry-#{n}", "Keep this event #{n}.", "bulk")
    end

    assert {:ok, []} =
             Episodes.search(c.history, %{text: "storage engine"},
               embedder: c.encoder,
               timeout_ms: 5_000
             )

    assert_received {:docs, docs}
    assert length(docs) == 128
    assert Enum.all?(docs, &String.starts_with?(&1, "Keep this event"))
    newer = %{c.history | epoch: "next"}
    encoder = Embeddings.new("fixture-r2", c.encoder.encode)

    assert {:ok, [pin]} =
             Episodes.search(newer, %{text: "storage engine", task: "service"}, embedder: encoder)

    assert pin["collection"] == Episodes.binding_digest(newer)
    assert {:error, :stale} = Episodes.fetch(c.history, [pin])
    assert_received {:docs, texts}
    assert "Persist to SQLite." in texts
  end

  test "a host revoking encoder permission after the query prevents document disclosure", c do
    access = start_supervised!({Agent, fn -> :allow end})

    grant = %{
      c.history
      | authorize: fn
          :embed, nil -> Agent.get(access, & &1)
          action, pin -> c.history.authorize.(action, pin)
        end
    }

    parent = self()

    encoder =
      Embeddings.new("short-lived", fn
        :query, _ ->
          Agent.update(access, fn _ -> :deny end)
          {:ok, [[1, 0]]}

        :document, _ ->
          send(parent, :exposed)
      end)

    assert {:ok, [%{"episode_id" => "lease"}]} =
             Episodes.search(grant, %{text: "lease"}, embedder: encoder)

    assert :deny == Agent.get(access, & &1)
    refute_received :exposed
  end

  test "corrections during scoring invalidate the entire candidate generation", c do
    encoder =
      Embeddings.new("test", fn
        :query, _ ->
          {:ok, [[1, 0]]}

        :document, docs ->
          put(c.history, "store", "Switch to files.", "service", [c.revision])
          {:ok, Enum.map(docs, &vector/1)}
      end)

    assert {:error, :stale} =
             Episodes.search(c.history, %{text: "storage engine"}, embedder: encoder)

    assert {:ok, []} = Episodes.search(c.history, %{text: "private alias"})
  end
end
