defmodule Lemieux.CLI.ProjectMemory.TerminalsTest do
  use ExUnit.Case, async: false

  import LemieuxTest.ProjectSearchFixtures

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Index, Search, Status, Store, Vectors}
  alias Lemieux.Embeddings
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.AgentMemory.Storage.Project
  alias Lemieux.Memory.Episodes

  @moduletag :distributed
  @moduletag :tmp_dir

  setup_all do
    unless Node.alive?() do
      {:ok, _} = Node.start(:"lmx-memory-test@127.0.0.1", name_domain: :longnames)
    end

    :ok
  end

  setup :setup_index

  setup do
    {:ok, _, other} =
      :peer.start_link(%{
        name: :"memory#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        args: [~c"-pa" | Enum.filter(:code.get_path(), &File.dir?/1)]
      })

    {:ok, _} = :erpc.call(other, Application, :ensure_all_started, [:elixir])
    %{other: other}
  end

  # A different VM can see that the first terminal is still running.
  # It cannot see whether the individual indexing worker survived.
  test "cancelling a build frees the writer even while the original VM stays up", c do
    seed(c, 1, 1)
    {job, worker} = hold(c.encoder)
    ref = Process.monitor(worker)
    assert {:error, :indexing} = :erpc.call(c.other, Index, :reconcile, [c.encoder])
    assert nil == Task.shutdown(job, :brutal_kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}
    assert :missing = Vectors.read(c.dir)
    assert {:ok, 2} = :erpc.call(c.other, Index, :reconcile, [c.encoder])
    assert_receive {:document, [_, _]}

    assert {:ok, [%{"key" => "@item-1"}], nil} =
             Search.project(c.encoder, "printing color", :interactive)

    refute_received {:document, _}
  end

  test "cancellation during a local read cannot strand the journal or project lock for a peer",
       c do
    seed(c, 1, 1)
    owner = self()

    task =
      Task.async(fn ->
        Project.locked(c.dir, fn ->
          Store.locked(c.dir, fn _, _ ->
            send(owner, :reading)
            Process.sleep(:timer.minutes(1))
          end)
        end)
      end)

    assert_receive :reading
    assert nil == Task.shutdown(task, :brutal_kill)
    assert {:ok, 2} = :erpc.call(c.other, Index, :reconcile, [c.encoder])
    assert_receive {:document, [_, _]}
  end

  test "a second terminal corrects and withdraws during a build and rotates the grant", c do
    seed(c, 1, 1)
    {:ok, [pin]} = Episodes.search(c.grant, %{id: "item-1"})
    {:ok, row} = Storage.recall({:project, c.dir}, "rule.1")
    {job, worker} = hold(c.encoder)

    args = [{:project, c.dir}, "rule.1", "Use A4 paper.", row["entry_id"]]
    assert {:ok, _} = :erpc.call(c.other, Storage, :set, args)

    assert {:error, :conflict} =
             Storage.set({:project, c.dir}, "rule.1", "Use A3.", row["entry_id"])

    assert :ok = :erpc.call(c.other, Episodes, :forget, [c.grant, pin["episode_revision"]])
    send(worker, :resume)
    assert {:error, :stale} = Task.await(job)
    assert :missing = Vectors.read(c.dir)

    assert {:ok, 1} = :erpc.call(c.other, Index, :reconcile, [c.encoder])
    assert_receive {:document, ["rule.1 Use A4 paper."]}
    assert {:ok, _} = Storage.set({:project, c.dir}, "other", "Use linen.")
    {late, pending} = hold(c.encoder)

    for enabled <- [false, true] do
      assert {:ok, _} = :erpc.call(c.other, ProjectMemory, :configure, [c.dir, enabled])
    end

    send(pending, :resume)
    assert {:error, :disabled} = Task.await(late)
    assert :missing = Vectors.read(c.dir)
    assert {:error, :unauthorized} = Search.project(c.encoder, "linen", :interactive)
  end

  test "terminals share the last complete generation across overlapping and repeated repairs",
       c do
    seed(c, 2, 1)
    assert {:ok, %{count: 3}} = Index.reindex(c.encoder)
    assert_receive {:document, [_, _, _]}
    saved = File.read!(Vectors.path(c.dir))
    {job, worker} = hold(c.encoder, &Index.reindex/1)

    assert %{"state" => "indexing", "indexed" => 3, "effective" => "search"} =
             :erpc.call(c.other, Status, :report, [c.encoder, true])

    assert {:error, :indexing} = :erpc.call(c.other, Index, :reindex, [c.encoder])

    assert {:ok, [%{"key" => "@item-1"}], nil} =
             :erpc.call(c.other, Search, :project, [c.encoder, "printing color", :interactive])

    {:ok, [pin]} = Episodes.search(c.grant, %{id: "item-1"})
    assert :ok = :erpc.call(c.other, Episodes, :forget, [c.grant, pin["episode_revision"]])
    send(worker, :resume)
    assert {:error, :stale} = Task.await(job)
    assert saved == File.read!(Vectors.path(c.dir))

    assert %{"state" => "stale", "effective" => "words", "eligible" => 2} =
             Status.report(c.encoder, true)

    for _ <- 1..2 do
      assert {:ok, %{count: 2}} = :erpc.call(c.other, Index, :reindex, [c.encoder])
      assert_receive {:document, [_, _] = texts}
      refute Enum.any?(texts, &String.contains?(&1, "quartz"))
      assert %{"state" => "ready", "indexed" => 2} = Status.report(c.encoder, true)
      assert {:ok, []} = Episodes.search(c.grant, %{id: "item-1"})
    end
  end

  defp hold(encoder, build \\ &Index.reconcile/1) do
    owner = self()

    blocked =
      Embeddings.new(encoder.embedder.id, fn :document, texts ->
        send(owner, {:encoding, self()})

        receive do
          :resume -> {:ok, Enum.map(texts, &vector/1)}
        after
          :timer.minutes(1) -> {:error, :timeout}
        end
      end)

    job = Task.async(fn -> build.(%{encoder | embedder: blocked}) end)
    assert_receive {:encoding, worker}
    {job, worker}
  end
end
