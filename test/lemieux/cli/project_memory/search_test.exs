defmodule Lemieux.CLI.ProjectMemory.SearchTest do
  # The fallback must reach the blocked encoder inside the real 500 ms
  # budget. Other tests can spend it on the file server before encoding.
  use ExUnit.Case, async: false

  import LemieuxTest.ProjectSearchFixtures

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Index, Search, Status, Vectors}
  alias Lemieux.Embeddings
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.AgentMemory.Storage.Project
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Query

  @moduletag :tmp_dir
  setup :setup_search

  test "episode filters and each reader's source permissions precede vector ranking", c do
    seed(c, 2, 1)
    assert {:ok, 3} = Index.reconcile(c.encoder)
    assert {:ok, reader} = ProjectMemory.grant(c.policy, :read, true)
    query = %{text: "printing color", task: "job-1", tags: ["tag-1"], kind: :decision}

    assert {:ok, [%{"episode_id" => "item-1"} = pin], nil} =
             Search.history(c.encoder, reader, query)

    refute Map.has_key?(pin, "excerpt")
    assert_received {:query, ["printing color"]}

    hidden = %{
      reader
      | authorize: fn
          :read, %{"episode_id" => "item-1"} -> :deny
          action, ref -> reader.authorize.(action, ref)
        end
    }

    assert {:ok, [], nil} = Search.history(c.encoder, hidden, query)
    assert {:ok, [], nil} = Search.history(c.encoder, hidden, %{query | text: "quartz"})
    assert {:ok, [], nil} = Search.history(c.encoder, reader, Map.put(query, :to, 1))
    assert {:ok, [], nil} = Search.history(c.encoder, reader, %{query | tags: ["tag-2"]})
    assert {:ok, [], nil} = Search.history(c.encoder, reader, %{text: "quartz", kind: :outcome})
    assert {:error, :invalid_query} = Search.history(c.encoder, reader, %{text: ""})
    refute_received {:query, _}
    assert {:ok, [], nil} = Search.history(c.encoder, hidden, %{text: "printing color"})
    assert_received {:query, ["printing color"]}
  end

  test "the caller can withhold embedding, fetch or capture readiness independently", c do
    seed(c, 1, 1)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    assert {:ok, words} = ProjectMemory.grant(c.policy, :read)

    assert {:ok, [%{"episode_id" => "item-1"}], :unavailable} =
             Search.history(c.encoder, words, %{text: "quartz"})

    assert {:ok, reader} = ProjectMemory.grant(c.policy, :read, true)

    assert {:error, :capture_pending} =
             Search.history(c.encoder, %{reader | ready: fn -> false end}, %{text: "quartz"})

    no_fetch = %{
      reader
      | authorize: fn
          :fetch, _ -> :deny
          action, ref -> reader.authorize.(action, ref)
        end
    }

    assert {:error, :unauthorized} = Search.history(c.encoder, no_fetch, %{text: "quartz"})
    refute_received {:query, _}
  end

  test "key search preserves the per-key grant and checks it again after encoding", c do
    seed(c, 1, 1)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    grant = ProjectMemory.decisions(c.policy)
    permitted = :atomics.new(1, [])

    grant = %{
      grant
      | authorize: fn
          :recall, "rule.1", _ -> if :atomics.get(permitted, 1) == 1, do: :allow, else: :deny
          _, _, _ -> :allow
        end
    }

    assert {:ok, [], nil} = Search.keys(c.encoder, grant, "sheet dimensions")
    assert {:ok, [], nil} = Search.keys(c.encoder, grant, "letter")
    refute_received {:query, _}
    :atomics.put(permitted, 1, 1)
    assert {:ok, [%{"key" => "rule.1"}], nil} = Search.keys(c.encoder, grant, "sheet dimensions")
    assert_received {:query, ["sheet dimensions"]}

    revoke =
      encoder(c, fn ->
        :atomics.put(permitted, 1, 0)
        {:ok, [[0, 1, 0]]}
      end)

    assert {:ok, [], :stale} = Search.keys(revoke, grant, "letter")
  end

  test "an inaccessible, slow, failing or incompatible service cannot hide a fresh word hit", c do
    seed(c, 1, 1)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    offline = %{c.encoder | digest: fn -> {:error, :unavailable} end}
    broken = encoder(c, fn -> raise "private diagnostic" end)
    empty = encoder(c, fn -> {:ok, []} end)
    wrong = encoder(c, fn -> {:ok, [[1]]} end)
    owner = self()

    slow =
      encoder(c, fn ->
        send(owner, {:encoding, self()})
        Process.sleep(:timer.minutes(1))
      end)

    for {service, reason} <- [
          {offline, :unavailable},
          {broken, :unavailable},
          {empty, :unavailable},
          {wrong, :incompatible},
          {%{slow | timeout_ms: 500}, :timeout}
        ] do
      assert {:ok, [%{"key" => "@item-1"}], ^reason} =
               Search.project(service, "quartz", :interactive)
    end

    assert_received {:encoding, worker}
    refute Process.alive?(worker)
    assert {:ok, [%{"key" => "rule.1"}], nil} = Search.project(offline, "rule.1", :interactive)
    refute_received {:query, _}
  end

  test "sensitive queries and source spans stay local and exact keys skip encoding", c do
    assert {:ok, _} = Storage.set({:project, c.dir}, "safe", "Use letter paper.")
    assert {:ok, _} = Storage.set({:project, c.dir}, "example", "A private key policy.")

    assert {:ok, _} =
             Episodes.put(c.grant, %{id: "sensitive"}, [source("Never commit credentials.")])

    assert {:ok, 1} = Index.reconcile(c.encoder)
    assert_received {:document, ["safe Use letter paper."]}
    refute_received {:document, _}

    assert {:ok, [%{"key" => "example"}], :sensitive} =
             Search.project(c.encoder, "private key", :operator)

    assert {:ok, [%{"key" => "safe"}], nil} = Search.project(c.encoder, "SAFE", :operator)
    refute_received {:query, _}
  end

  test "a changed source between selecting and expanding a pin fails closed", c do
    seed(c, 1, 1)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    assert {:ok, request} = Search.request(c.encoder, "printing color", :interactive)
    assert {:ok, query} = Query.new(request.filters, [], request.limit)
    assert {:ok, %{pins: [pin]} = selected} = Search.select(request, query)
    attrs = %{id: "item-1", supersedes: [pin["episode_revision"]]}
    assert {:ok, _} = Episodes.put(c.grant, attrs, [source("Use ochre.", 2)])
    assert {:error, :stale} = Search.fetch(request, selected)
    assert {:ok, [], :indexing} = Search.project(c.encoder, "quartz", :interactive)

    assert {:ok, [%{"excerpt" => "Use ochre."}], :indexing} =
             Search.project(c.encoder, "ochre", :interactive)

    assert {:ok, 2} = Index.reconcile(c.encoder)
    assert_received {:document, ["Use ochre."]}
  end

  test "an expired key and episode cannot be returned or reindexed, even before pruning", c do
    assert {:ok, row} = Storage.set({:project, c.dir}, "paper", "Use letter paper.", nil, 3600)
    attrs = %{id: "short", expires_at: row["expires_at"] - 60}
    assert {:ok, revision} = Episodes.put(c.grant, attrs, [source("Use quartz.")])
    assert {:ok, 2} = Index.reconcile(c.encoder)
    assert {:ok, request} = Search.request(c.encoder, "printing color", :interactive)
    assert {:ok, query} = Query.new(request.filters, [], request.limit)
    assert {:ok, %{pins: [_]} = selected} = Search.select(request, query)
    # Move the snapshot deadline across the boundary without relying on
    # how fast this machine can build the index or schedule the test.
    assert selected.snapshot.expires == attrs.expires_at
    expired = System.system_time(:second) - 1
    assert {:error, :stale} = Search.fetch(request, put_in(selected.snapshot.expires, expired))

    # Independently load expired sources from both real stores. Only the
    # host fixture can backdate a saved key. The CLI cannot revive one.
    assert :ok =
             Project.update(c.dir, "paper", false, fn slot, _ ->
               {:ok, put_in(slot, ["active", "expires_at"], expired), :ok}
             end)

    retired = %{id: "short", expires_at: expired, supersedes: [revision]}
    assert {:ok, _} = Episodes.put(c.grant, retired, [source("Use quartz.", 2)])
    assert {:error, :stale} = Search.fetch(request, selected)
    assert {:ok, [], nil} = Search.project(c.encoder, "printing color", :operator)
    assert {:ok, [], nil} = Search.project(c.encoder, "letter", :operator)
    assert %{"eligible" => 0, "indexed" => 0, "state" => "stale"} = Status.report(c.encoder, true)
    assert {:ok, %{count: 0}} = Index.reindex(c.encoder)
    assert %{"state" => "empty", "pending" => 0} = Status.report(c.encoder, true)
    assert :missing = Vectors.read(c.dir)
    assert :ok = ProjectMemory.prune(c.dir)
    assert {:ok, 0} = Index.reconcile(c.encoder)
    assert_received {:query, ["printing color"]}
    refute_received {:query, _}
  end

  defp encoder(c, fun) do
    %{c.encoder | embedder: Embeddings.new(c.encoder.embedder.id, fn :query, [_] -> fun.() end)}
  end
end
