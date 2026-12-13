defmodule RelationsMemory.BackendTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Entry, Harness, Memory, Store}
  alias Lemieux.Extensions.{AgentMemory, SourceMemory}
  alias Lemieux.Providers.Scripted
  alias Relations.Stores
  alias RelationsMemory.{Backend, Migration}

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    manager = :"keyed_#{System.unique_integer([:positive])}"
    start_supervised!({Stores, name: manager, root: Path.join(dir, "graphs"), max_open: 1})
    sup = :"keyed_runtime_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: sup})

    %{
      supervisor: sup,
      store: Store.JSONL.new(Path.join(dir, "sessions")),
      manager: manager,
      graph: [backend: {Backend, manager}],
      local: [directory: dir]
    }
  end

  for backend <- [:local, :graph] do
    @backend backend
    test "#{backend} shares the keyed contract across interruptions and corrections", c do
      opts = c[@backend]
      m = grant(opts)
      first = user("quartz and teal (private)")
      assert {:error, :not_found} = Memory.recall(m, ["press"])
      assert {:ok, row} = save(m, first, "press", "quartz")
      restart(c, m, @backend)
      assert {:ok, ^row} = save(grant(opts), first, "press", "quartz")
      assert {:ok, _} = save(m, first, "web", "teal")
      assert {:error, :not_found} = Memory.recall(m, ["press", "missing"])
      assert {:ok, [web, ^row]} = Memory.recall(m, ["web", "press"])
      assert web["excerpt"] == "teal"
      assert row["revision"] == Lemieux.Contract.sha256(Entry.encode!(first))
      refute inspect(row) =~ "private"
      assert {:error, :conflict} = save(m, user("amber"), "press", "amber")
      next = user("sage")
      assert {:ok, _} = save(m, next, "press", "sage", first.id)
      assert {:error, :withdrawn} = save(m, first, "press", "quartz")
      assert {:error, :conflict} = Memory.forget(m, "press", first.id)
      assert :ok = Memory.forget(m, "press", next.id)
      restart(c, m, @backend)
      assert :ok = Memory.forget(m, "press", next.id)
      assert {:ok, [^web]} = Memory.list(m)
      assert {:ok, %{"active" => 1, "withdrawn" => 1}} = Memory.status(m)
      assert :ok = Memory.prune(m)
      assert {:error, :withdrawn} = save(m, next, "press", "sage")
      expired = %{first | at: DateTime.add(first.at, -60)}
      assert {:error, :expired} = save(grant(opts, ttl_seconds: 1), expired, "old", "teal")
    end

    test "#{backend} refuses stale review and serializes concurrent CAS", c do
      m = grant(c[@backend])
      {:ok, first} = save(m, user("a"), "alias", "a")
      {:ok, _} = save(m, user("a"), "keeper", "a")
      {:ok, [proposal]} = Memory.Review.propose(m)

      results =
        Enum.map(["b", "c"], fn text ->
          Task.async(fn -> save(m, user(text), "alias", text, first["entry_id"]) end)
        end)
        |> Task.await_many()

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert {:error, :conflict} in results
      assert {:error, :conflict} = Memory.Review.approve(m, proposal)
      {:ok, _} = save(m, user("a"), "repeat", "a")
      {:ok, [next]} = Memory.Review.propose(m)
      assert :ok = Memory.Review.approve(m, next)
      assert :ok = Memory.Review.approve(m, next)
    end

    @tag capture_log: true
    test "#{backend} supplies cited evidence to the provider and rechecks access on retry", c do
      opts = c[@backend]
      {:ok, access} = Agent.start_link(fn -> :allow end)
      m = grant(opts, authorize: fn _, _, _ -> Agent.get(access, & &1) end)
      {:ok, _} = save(m, user("Use quartz"), "press", "quartz")
      restart(c, m, @backend)
      {cold, {:ok, [_]}} = :timer.tc(fn -> Memory.recall(m, ["press"]) end)
      {total, reads} = :timer.tc(fn -> for _ <- 1..20, do: Memory.recall(m, ["press"]) end)
      assert Enum.all?(reads, &match?({:ok, [%{"excerpt" => "quartz"}]}, &1))

      {:ok, h} =
        Harness.assemble(Harness.new(), [
          {AgentMemory, mode: :project, memory: m, recall_keys: ["press"], timeout_ms: 2000}
        ])

      model = fn request ->
        text =
          if Enum.any?(
               request.entries,
               &(&1.payload["source"] == "source_memory" and
                   String.contains?(&1.payload["text"], "quartz"))
             ), do: "quartz", else: "unset"

        Scripted.complete(text)
      end

      revoke = fn _ ->
        Agent.update(access, fn _ -> :deny end)
        Scripted.stream_timeout()
      end

      provider = Scripted.new([model, revoke, model])

      opts = [
        supervisor: c.supervisor,
        store: c.store,
        harness: h,
        provider: provider,
        model: "test:scripted",
        provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
      ]

      assert {:ok, %{text: "quartz"} = run} = Lemieux.run("Prepare press", opts)
      assert [%{"keys" => ["press"], "outcome" => "selected"} = prepared] = receipts(run)
      snapshot = Enum.find(run.entries, &(&1.type == :request))
      assert SourceMemory.delivered?(prepared, snapshot.payload)
      assert {:ok, %{text: "unset"} = retried} = Lemieux.run("Prepare press", opts)

      assert [%{"outcome" => "selected"}, %{"outcome" => "unauthorized"}] = receipts(retried)

      assert [_, _, retry] = Scripted.requests(provider)
      refute inspect(retry.entries) =~ "quartz"
      restart(c, m, @backend)

      if System.get_env("RELATIONS_MEMORY_REPORT") == "1" do
        path = if @backend == :graph, do: "graphs", else: Memory.scope(m)
        files = Path.wildcard(Path.join([c.tmp_dir, path, "**", "*"]), match_dot: true)
        bytes = Enum.sum(for path <- files, File.regular?(path), do: File.stat!(path).size)

        IO.puts(
          JSON.encode!(%{
            store: @backend,
            first_us: cold,
            warm_mean_us: div(total, 20),
            file_bytes: bytes
          })
        )
      end
    end
  end

  test "a committed passage can be migrated again after losing acknowledgement", c do
    local = grant(c.local)
    graph = grant(c.graph)
    provider = Scripted.new([Scripted.complete("ok")])

    {:ok, result} =
      Lemieux.run("approved quartz, private notes",
        supervisor: c.supervisor,
        store: c.store,
        provider: provider,
        model: "test:scripted"
      )

    source = Enum.find(result.entries, &(&1.type == :user))

    {:ok, row} =
      Memory.record(local, {result.session_id, source}, %{key: "press", excerpt: "quartz"})

    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        send(parent, {:committed, Migration.copy(c.store, graph, row)})
        Process.sleep(:infinity)
      end)

    assert_receive {:committed, {:ok, ^row}}
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    restart(c, graph, :graph)
    assert {:ok, ^row} = Migration.copy(c.store, graph, row)
    assert {:ok, [^row]} = Memory.list(graph)

    assert {:error, :source_mismatch} =
             Migration.copy(c.store, graph, Map.put(row, "revision", "changed"))

    assert {:error, :source_mismatch} =
             Migration.copy(c.store, graph, Map.put(row, "expires_at", 1))

    :ok = Memory.forget(graph, "press", source.id)
    assert {:error, :withdrawn} = Migration.copy(c.store, graph, row)
  end

  test "an unavailable manager never yields a successful empty read", c do
    assert :ok = stop_supervised({Stores, c.manager})
    assert {:error, :unavailable} = Memory.list(grant(c.graph))
  end

  test "a full manager refuses a cold scope and never falls back to the resident graph", c do
    m = grant(c.graph)
    other = grant(c.graph, scope: {:principal, "one"})
    assert {:ok, _} = save(m, user("amber"), "press", "amber")
    assert {:error, :busy} = Memory.recall(other, ["press"])
    assert :ok = Stores.close(c.manager, Memory.scope(m))
    assert {:error, :not_found} = Memory.recall(other, ["press"])
    assert :ok = Stores.close(c.manager, Memory.scope(other))
    assert {:ok, [%{"excerpt" => "amber"}]} = Memory.recall(m, ["press"])
  end

  defp receipts(run) do
    for %{type: :extension_state, payload: %{"namespace" => "agent_memory.recall", "value" => r}} <-
          run.entries,
        do: r
  end

  defp restart(_, _, :local), do: :ok
  defp restart(c, m, :graph), do: assert(:ok = Stores.close(c.manager, Memory.scope(m)))

  defp grant(opts, overrides \\ []) do
    {:ok, m} = Memory.new(Keyword.merge([scope: {:agent, "one"}] ++ opts, overrides))
    m
  end

  defp user(text), do: Entry.new(:user, %{"text" => text})

  defp save(m, source, key, text, prior \\ nil),
    do:
      Memory.record(m, {"session", source}, %{key: key, excerpt: text, previous_entry_id: prior})
end
