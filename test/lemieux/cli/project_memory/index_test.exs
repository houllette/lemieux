defmodule Lemieux.CLI.ProjectMemory.IndexTest do
  use ExUnit.Case, async: true, group: :project_memory_index

  import LemieuxTest.ProjectSearchFixtures

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Encoder, Index, Indexer, Search, Vectors}
  alias Lemieux.{Contract, Embeddings}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Memory.Episodes

  @moduletag :tmp_dir
  setup :setup_search

  defp reopen(c) do
    assert {:ok, policy} = ProjectMemory.enrollment(c.dir)
    Encoder.resolve(c.config, [memory_timeout_ms: c.encoder.timeout_ms], policy, c.opts)
  end

  test "a repair queued during a refresh uses the latest sources without a second writer", c do
    assert :ok = seed(c, 1, 0)
    runtime = :"index_refresh_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    session = self()
    encoder = pausing_encoder(c.encoder, :document)
    indexer = start_supervised!({Indexer, {runtime, session, encoder}})
    assert_receive {:encoding, first, [original]}

    assert {:ok, _} = Storage.set({:project, c.dir}, "paper", "Use letter paper.")
    assert :ok = Indexer.changed(runtime, session)
    assert %{pending: true, task: refresh} = :sys.get_state(indexer)
    repair = Task.async(fn -> Indexer.repair(runtime, session, :reindex) end)
    LemieuxTest.Sync.state(indexer, &match?(%{repair: {:queued, _}, task: ^refresh}, &1))
    assert {:error, :indexing} = Indexer.repair(runtime, session, :reindex)
    refute_received {:encoding, _, _}

    send(first, :resume)
    assert_receive {:encoding, next, texts}
    assert Enum.sort(texts) == Enum.sort([original, "paper Use letter paper."])
    assert :missing = Vectors.read(c.dir)
    send(next, :resume)
    assert {:ok, %{count: 2}} = Task.await(repair)
    assert {:ok, %{rows: rows}} = Vectors.read(c.dir)
    assert map_size(rows) == 2
  end

  test "the indexer backs off for a missing model but treats a busy journal as contention", c do
    assert :ok = seed(c, 1, 0)
    runtime = :"index_recovery_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    digest = Path.join(c.tmp_dir, "model.digest")
    encoder = %{c.encoder | digest: fn -> File.read(digest) end}
    indexer = start_supervised!({Indexer, {runtime, self(), encoder}})

    # Watch the retry decision directly. Waiting for the next timer to fire
    # would couple a recovery assertion to the machine's scheduling delay.
    LemieuxTest.Sync.state(indexer, &(&1.backoff > 2_000))
    assert :missing = Vectors.read(c.dir)
    refute_received {:document, _}

    File.write!(digest, Contract.sha256("weights"))
    assert {:ok, %{count: 1}} = Indexer.repair(runtime, self(), :reindex)
    assert_receive {:document, [_]}
    assert %{backoff: 2_000} = :sys.get_state(indexer)
    published = File.read!(Vectors.path(c.dir))

    assert {:error, :busy} =
             ProjectMemory.Store.locked(c.dir, fn _, _ ->
               Indexer.repair(runtime, self(), :reindex)
             end)

    assert %{backoff: 2_000} = :sys.get_state(indexer)
    assert File.read!(Vectors.path(c.dir)) == published
  end

  @tag timeout: :timer.minutes(3)
  test "a restart reuses the entire 512-revision journal and 128 keys, with a single query vector",
       c do
    assert :ok = seed(c, 512, 128)
    assert {:ok, []} = ProjectMemory.search(c.dir, "printing color")
    assert {:ok, 640} = Index.reconcile(c.encoder)
    assert length(documents(640)) == 640

    path = Vectors.path(c.dir)
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    bytes = File.read!(path)
    refute bytes =~ "quartz"
    refute bytes =~ "rule.1"
    refute bytes =~ "letter"
    refute bytes =~ "origin-1"
    fresh = reopen(c)
    assert {:ok, 640} = Index.reconcile(fresh)

    assert {:ok, [%{"key" => "@item-1", "excerpt" => "Use quartz for press exports."}], nil} =
             Search.project(fresh, "printing color", :interactive)

    assert_received {:query, ["printing color"]}

    assert {:ok, [%{"key" => "rule.1", "excerpt" => "Use letter paper."}], nil} =
             Search.project(fresh, "sheet dimensions", :operator)

    assert_received {:query, ["sheet dimensions"]}
    refute_received {:query, _}
    refute_received {:document, _}
    assert File.read!(path) == bytes
  end

  test "corrections re-encode the changed source alone and withdrawal survives deletion and rebuild",
       c do
    assert :ok = seed(c, 2, 2)
    assert {:ok, 4} = Index.reconcile(c.encoder)
    documents(4)
    assert {:ok, [pin]} = Episodes.search(c.grant, %{id: "item-1"})

    assert {:ok, _} =
             Episodes.summarize(c.grant, pin["episode_revision"], %{
               text: "reviewed alias",
               generator: "v1"
             })

    assert {:ok, %{count: 4} = summarized} = Index.refresh(c.encoder, nil)
    refute_received {:document, _}

    # Key edits leave the episode journal unchanged. A correction also
    # leaves the key count alone, so both checks need the prior stamp.
    assert {:ok, _} = Storage.set({:project, c.dir}, "third", "Use linen.")
    assert {:ok, %{count: 5} = added} = Index.refresh(c.encoder, summarized)
    assert documents(1) == ["third Use linen."]
    assert {:ok, row} = Storage.recall({:project, c.dir}, "third")
    assert {:ok, _} = Storage.set({:project, c.dir}, "third", "Use A4.", row["entry_id"])
    assert {:ok, %{count: 5} = corrected} = Index.refresh(c.encoder, added)
    assert documents(1) == ["third Use A4."]
    assert {:ok, [other]} = Episodes.search(c.grant, %{id: "item-2"})
    assert :ok = Episodes.forget(c.grant, other["episode_revision"])
    assert {:ok, %{count: 4} = current} = Index.refresh(c.encoder, corrected)
    refute_received {:document, _}

    # An intact index with a current stamp needs no model lookup. Losing
    # its vector file requires a rebuild even with the same sources.
    unavailable = %{c.encoder | digest: fn -> {:error, :unavailable} end}
    assert {:ok, ^current} = Index.refresh(unavailable, current)

    File.rm!(Vectors.path(c.dir))
    assert {:ok, %{count: 4}} = Index.refresh(c.encoder, current)
    assert {:ok, %{rows: rows}} = Vectors.read(c.dir)
    assert map_size(rows) == 4
    docs = documents(4)
    refute Enum.any?(docs, &String.contains?(&1, ["reviewed alias", "Deploy service 2", "linen"]))
    assert {:ok, [^pin]} = Episodes.search(c.grant, %{text: "reviewed alias"})
    assert {:ok, []} = Episodes.search(c.grant, %{id: "item-2"})

    assert {:ok, 4} =
             Index.reconcile(%{
               c.encoder
               | digest: fn -> {:ok, Contract.sha256("replacement")} end
             })

    assert Enum.sort(documents(4)) == Enum.sort(docs)
  end

  test "a competing correction wins during a cold build and a second writer coalesces", c do
    assert :ok = seed(c, 18, 1)
    {job, worker} = suspend(c, :document, &Index.reconcile/1)
    assert {:error, :indexing} = Index.reconcile(c.encoder)
    refute_received {:document, _}
    assert {:ok, [pin]} = Episodes.search(c.grant, %{id: "item-1"})
    attrs = %{id: "item-1", supersedes: [pin["episode_revision"]]}
    assert {:ok, _} = Episodes.put(c.grant, attrs, [source("Use indigo instead.", 20)])
    assert {:error, :conflict} = Episodes.put(c.grant, attrs, [source("Use amber.", 21)])
    send(worker, :resume)
    assert {:error, :stale} = Task.await(job)
    refute_received {:encoding, _, _}
    assert :missing = Vectors.read(c.dir)
    assert {:ok, 19} = Index.reconcile(c.encoder)
    docs = documents(19)
    refute Enum.any?(docs, &String.contains?(&1, "quartz"))
    assert "Use indigo instead." in docs
    assert {:ok, [], nil} = Search.project(c.encoder, "printing color", :interactive)
  end

  test "forget while a question is being encoded forces fresh word results", c do
    seed(c, 1, 1)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    documents(2)
    {job, worker} = suspend(c, :query, &Search.project(&1, "printing color", :interactive))
    assert {:ok, [pin]} = Episodes.search(c.grant, %{id: "item-1"})
    assert :ok = Episodes.forget(c.grant, pin["episode_revision"])
    assert {:ok, _} = Storage.set({:project, c.dir}, "replacement", "Use green printing color.")
    send(worker, :resume)
    assert {:ok, [%{"key" => "replacement"}], :stale} = Task.await(job)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    assert documents(1) == ["replacement Use green printing color."]
    assert :ok = ProjectMemory.prune(c.dir)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    refute_received {:document, _}
    assert {:ok, []} = Episodes.search(c.grant, %{id: "item-1"})
  end

  test "disable rotates authority and rejects late publication even after immediate re-enrollment",
       c do
    seed(c, 1, 1)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    documents(2)
    assert {:ok, _} = Storage.set({:project, c.dir}, "extra", "Blue.")
    {job, worker} = suspend(c, :document, &Index.reconcile/1)
    assert {:ok, _} = ProjectMemory.configure(c.dir, false)
    assert :missing = Vectors.read(c.dir)
    assert {:ok, _} = ProjectMemory.configure(c.dir, true)
    send(worker, :resume)
    assert {:error, :disabled} = Task.await(job)
    assert {:error, :unauthorized} = Search.project(c.encoder, "printing color", :operator)
    assert :missing = Vectors.read(c.dir)
    fresh = reopen(c)
    assert {:ok, 3} = Index.reconcile(fresh)
    assert length(documents(3)) == 3
  end

  test "a config edit interrupts pending work and a changed tag cannot mix batches", c do
    seed(c, 18, 1)
    {job, worker} = suspend(c, :document, &Index.reconcile/1)
    File.write!(c.config.path, JSON.encode!(%{"memory_search" => %{"mode" => "off"}}))
    send(worker, :resume)
    assert {:error, :disabled} = Task.await(job)
    refute_received {:encoding, _, _}
    assert :missing = Vectors.read(c.dir)

    File.write!(c.config.path, JSON.encode!(settings()))
    counter = :counters.new(1, [])

    digest = fn ->
      :counters.add(counter, 1, 1)
      version = if :counters.get(counter, 1) <= 2, do: "first", else: "second"
      {:ok, Contract.sha256(version)}
    end

    assert {:error, :incompatible} = Index.reconcile(%{c.encoder | digest: digest})
    assert_received {:document, first}
    assert length(first) < 19
    refute_received {:document, _}
    assert :missing = Vectors.read(c.dir)
  end

  test "a valid envelope cannot smuggle non-unit or non-finite document vectors", c do
    seed(c, 1, 0)
    assert {:ok, 1} = Index.reconcile(c.encoder)
    documents(1)
    assert {:ok, index} = Vectors.read(c.dir)
    [id] = Map.keys(index.rows)

    for bad <- [<<0::96>>, <<2.0::float-32, 0::64>>, <<0x7F800000::32, 0::64>>] do
      assert :ok = Vectors.write(c.dir, %{index | rows: %{id => bad}})
      assert :invalid = Vectors.read(c.dir)
      assert {:ok, [], :indexing} = Search.project(c.encoder, "printing color", :interactive)
      refute_received {:query, _}
    end

    assert {:ok, 1} = Index.reconcile(c.encoder)
    assert documents(1) == ["Use quartz for press exports."]
  end

  test "a failed cache cleanup cannot prevent withdrawal and can be retried", c do
    path = Vectors.path(c.dir)
    File.mkdir!(path)

    assert {:ok, %{"enabled" => false, "index_cleanup" => "failed"}} =
             ProjectMemory.configure(c.dir, false)

    refute Encoder.active?(c.encoder)
    File.rmdir!(path)
    assert {:ok, status} = ProjectMemory.configure(c.dir, false)
    refute Map.has_key?(status, "index_cleanup")
  end

  test "corrupt, shared, truncated, symlink and incomplete indexes cannot supply evidence", c do
    seed(c, 1, 1)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    documents(2)
    file = Vectors.path(c.dir)
    original = File.read!(file)
    File.chmod!(file, 0o644)
    assert :invalid = Vectors.read(c.dir)
    File.chmod!(file, 0o600)
    File.write!(file, binary_part(original, 0, byte_size(original) - 1))
    assert :invalid = Vectors.read(c.dir)
    assert {:ok, [], :indexing} = Search.project(c.encoder, "printing color", :interactive)
    refute_received {:query, _}
    File.write!(file <> ".pending", "interrupted")
    assert {:ok, 2} = Index.reconcile(c.encoder)
    assert length(documents(2)) == 2
    refute File.exists?(file <> ".pending")
    assert {:ok, index} = Vectors.read(c.dir)
    [keep | _] = Map.keys(index.rows)
    assert :ok = Vectors.write(c.dir, %{index | rows: Map.take(index.rows, [keep])})
    assert {:ok, [], :indexing} = Search.project(c.encoder, "printing color", :interactive)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    assert length(documents(1)) == 1

    target = c.dir <> ".unrelated"
    File.rename!(file, target)
    File.ln_s!(target, file)
    assert :invalid = Vectors.read(c.dir)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    assert File.read!(target) == original
    assert File.lstat!(file).type == :regular
    assert length(documents(2)) == 2
  end

  test "key revocation during a build, changed dimensions and bad outputs never publish", c do
    seed(c, 1, 1)
    {job, worker} = suspend(c, :document, &Index.reconcile/1)
    assert {:ok, row} = Storage.recall({:project, c.dir}, "rule.1")
    assert :ok = Storage.forget({:project, c.dir}, "rule.1", row["entry_id"])
    send(worker, :resume)
    assert {:error, :stale} = Task.await(job)
    assert :missing = Vectors.read(c.dir)
    assert {:ok, 1} = Index.reconcile(c.encoder)
    assert documents(1) == ["Use quartz for press exports."]
    assert {:ok, _} = Storage.set({:project, c.dir}, "new", "Another decision.")
    wrong = replace_encoder(c.encoder, fn _, _ -> {:ok, [[1, 2]]} end)
    assert {:error, :incompatible} = Index.reconcile(wrong)
    broken = replace_encoder(c.encoder, fn _, _ -> {:ok, [[0, 0, 0]]} end)
    assert {:error, :unavailable} = Index.reconcile(broken)
    assert {:ok, [], :indexing} = Search.project(c.encoder, "printing color", :interactive)
    refute_received {:query, _}
  end

  test "a partial or interrupted manual repair cannot publish over a complete generation", c do
    seed(c, 16, 1)
    assert {:ok, 17} = Index.reconcile(c.encoder)
    documents(17)
    saved = File.read!(Vectors.path(c.dir))
    owner = self()

    fail_second =
      replace_encoder(c.encoder, fn :document, texts ->
        send(owner, {:page, length(texts)})
        if length(texts) == 16, do: {:ok, List.duplicate([4, 1, 2], 16)}, else: {:error, :offline}
      end)

    assert {:error, _} = Index.reindex(fail_second)
    assert_received {:page, 16}
    assert_received {:page, 1}
    assert saved == File.read!(Vectors.path(c.dir))

    {job, worker} = suspend(c, :document, &Index.reindex/1)
    assert {:ok, _} = ProjectMemory.configure(c.dir, false)
    assert {:ok, _} = ProjectMemory.configure(c.dir, true)
    send(worker, :resume)
    assert {:error, :disabled} = Task.await(job)
    assert :missing = Vectors.read(c.dir)
    assert {:error, :disabled} = Index.reindex(c.encoder)
    assert {:ok, %{"history" => 16}} = ProjectMemory.counts(c.dir)

    assert {:ok, %{"excerpt" => "Use letter paper."}} =
             Storage.recall({:project, c.dir}, "rule.1")
  end

  defp replace_encoder(encoder, fun) do
    %{encoder | embedder: Embeddings.new(encoder.embedder.id, fun)}
  end

  defp suspend(c, intent, action) do
    paused = pausing_encoder(c.encoder, intent)
    job = Task.async(fn -> action.(paused) end)
    assert_receive {:encoding, worker, _}
    {job, worker}
  end

  defp pausing_encoder(encoder, intent) do
    owner = self()

    replace_encoder(encoder, fn ^intent, texts ->
      send(owner, {:encoding, self(), texts})

      receive do
        :resume -> {:ok, Enum.map(texts, &vector/1)}
      after
        :timer.minutes(1) -> :error
      end
    end)
  end

  defp documents(n, acc \\ [])
  defp documents(0, acc), do: acc

  defp documents(n, acc) do
    assert_received {:document, batch}
    assert length(batch) in 1..128 and :erlang.iolist_size(batch) <= 65_536
    documents(n - length(batch), acc ++ batch)
  end
end
