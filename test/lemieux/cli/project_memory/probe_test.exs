defmodule Lemieux.CLI.ProjectMemory.ProbeTest do
  # These probes deliberately update a live journal inside a bounded query.
  # Keep them off the file server while the large restart fixture rebuilds.
  use ExUnit.Case, async: true, group: :project_memory_index

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Index, Vectors}
  alias Lemieux.{Contract, Embeddings}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.AgentMemory.Storage.Project
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.ProjectSearchFixtures, as: Source
  alias LemieuxTest.RecallFixtures, as: Fixture

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    runtime = :"lmx_probe_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    c = Fixture.offline_workspace(dir, runtime)
    {:ok, _} = Storage.set({:project, c.dir}, "paper", "Use letter paper.", nil, 3600)

    {:ok, revision} =
      Episodes.put(c.grant, %{id: "ink"}, [Source.source("Use quartz for press exports.")])

    assert {:ok, 2} = Index.reconcile(c.encoder)
    %{c: c, revision: revision}
  end

  test "every source is checked again under a fresh call id, including hidden competitors", %{
    c: c
  } do
    for deny_when <- [0, 1] do
      state = :atomics.new(1, [])
      owner = self()

      check = fn
        %{name: "episode_fetch", id: id, arguments: pin}, %{call_id: id} ->
          round = :atomics.get(state, 1)
          send(owner, {:checked, round, id, pin})
          if round == deny_when, do: {:deny, "narrowed"}, else: :allow

        _, _ ->
          :allow
      end

      turn = probe(c, fn -> :atomics.put(state, 1, 1) end, before_tool_call: check)
      assert_receive {:checked, 0, first, %{"revision" => revision}}
      assert_receive {:checked, 1, second, %{"revision" => ^revision}}
      assert first != second
      assert turn["outcome"] == "stale"
      refute turn["proposal_sha256"]
    end
  end

  test "a new key outside the authorized list invalidates the result", %{c: c} do
    write = fn ->
      {:ok, _} = Storage.set({:project, c.dir}, "ink", "Use blue for press exports.")
    end

    assert %{"outcome" => "stale"} = probe(c, write)
  end

  test "a second reader correcting a journal decision wins before the probe returns", %{
    c: c,
    revision: revision
  } do
    # Only the correction needs to race the query. Give the second reader
    # its own grant before the window opens, as a running terminal would.
    {:ok, operator} = ProjectMemory.operator(c.dir)
    {:ok, other} = ProjectMemory.grant(operator, :operator)
    attrs = %{id: "ink", supersedes: [revision]}
    correction = Source.source("Use indigo for press exports.", 2)
    replace = fn -> {:ok, _} = Episodes.put(other, attrs, [correction]) end

    assert %{"outcome" => "stale"} = probe(c, replace)
    assert {:ok, 2} = Index.reconcile(c.encoder)
    assert %{"semantic" => "miss"} = probe(c, fn -> :ok end)
  end

  test "a key expiring during the call invalidates a still-live history suggestion", %{c: c} do
    expire = fn ->
      :ok =
        Project.update(c.dir, "paper", false, fn slot, _ ->
          {:ok, put_in(slot, ["active", "expires_at"], System.system_time(:second) - 1), :ok}
        end)
    end

    assert %{"outcome" => "stale"} = probe(c, expire)
    assert {:ok, 1} = Index.reconcile(c.encoder)
    assert %{"semantic" => "proposed"} = probe(c, fn -> :ok end)
  end

  test "a tag swap between encoding and final publication cannot suggest a source", %{c: c} do
    flag = :atomics.new(1, [])

    digest = fn ->
      model = if :atomics.get(flag, 1) == 0, do: "weights", else: "other"
      {:ok, Contract.sha256(model)}
    end

    receipt = probe(c, fn -> :atomics.put(flag, 1, 1) end, [], digest)
    assert receipt["semantic"] == "incompatible"
    refute receipt["proposal_sha256"]
  end

  test "large batches preserve scalar scores, input order, missing vectors and odd widths" do
    a = Vectors.pack(for n <- 1..769, do: n)
    b = Vectors.pack(for n <- 1..769, do: 1 - n)
    rows = Enum.take(Stream.cycle([a, nil, b]), 513)
    expected = Enum.map(rows, fn x -> if x, do: Vectors.similarity(a, x), else: 0.0 end)
    assert Vectors.scores(rows, a) == expected
    assert_in_delta hd(expected), 1.0, 1.0e-6
    assert List.last(expected) < -0.99
  end

  defp probe(c, change, hooks \\ [], digest \\ nil) do
    owner = self()

    factory = fn model ->
      {base, identity} = Source.factory(owner).(model)

      query =
        Embeddings.new(base.id, fn :query, texts ->
          change.()
          base.encode.(:query, texts)
        end)

      {query, digest || identity}
    end

    {session, {Scripted, agent} = provider} =
      Fixture.start(c, [Scripted.complete("ok")], memory_encoder: factory, extra_hooks: hooks)

    try do
      assert {[], receipt} = Fixture.ask(session, provider, "printing color")
      assert %{"delivered" => false, "added_bytes" => 0, "sources" => []} = receipt
      assert_received {:query, ["printing color"]}
      receipt
    after
      GenServer.stop(session)
      Agent.stop(agent)
    end
  end
end
