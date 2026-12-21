defmodule Lemieux.Memory.BackendTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Entry, Harness, Memory, Session, Tool}
  alias Lemieux.Extensions.{AgentMemory, Continuity}
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.ContinuityFixtures, as: Host

  defmodule Store do
    @behaviour Memory.Backend
    @impl true
    def transact(pid, scope, change) do
      Agent.get_and_update(pid, fn state ->
        case change.(state[scope]) do
          {:ok, bytes, reply} -> {reply, Map.put(state, scope, bytes)}
          error -> {error, state}
        end
      end)
    end
  end

  setup do
    {:ok, pid} = Agent.start_link(fn -> %{} end)
    opts = [backend: {Store, pid}, scope: {:principal, "one"}]
    {:ok, m} = Memory.new(opts)
    %{pid: pid, m: m, opts: opts}
  end

  test "the host chooses exactly one backend for a durable grant", c do
    for opts <- [
          Keyword.put(c.opts, :scope, {:session, self()}),
          Keyword.put(c.opts, :directory, "/tmp"),
          Keyword.put(c.opts, :backend, {String, nil}),
          Keyword.delete(c.opts, :backend)
        ] do
      assert {:error, :invalid_memory_grant} = Memory.new(opts)
    end

    assert {:ok, _} = AgentMemory.init(mode: :project, memory: c.m)
    assert {:error, _} = AgentMemory.init(mode: :project, memory: c.m, context_only: true)

    assert {:ok, _} =
             AgentMemory.init(
               mode: :project,
               memory: c.m,
               context_only: true,
               recall_keys: ["x"],
               access: :read_only,
               required: true
             )
  end

  test "a damaged or transplanted document fails closed for reads and writes", c do
    source = {"op", Entry.new(:user, %{"text" => "exact"})}
    attrs = %{key: "policy", excerpt: "exact"}
    assert {:ok, row} = Memory.record(c.m, source, attrs)
    assert {:ok, [^row]} = Memory.recall(c.m, ["policy"])
    assert {:ok, [^row]} = Memory.list(c.m)
    assert {:ok, %{"active" => 1}} = Memory.status(c.m)
    {:ok, other} = Memory.new(Keyword.put(c.opts, :scope, {:agent, "one"}))
    bytes = Agent.get(c.pid, &Map.fetch!(&1, Memory.scope(c.m)))

    for bad <- [bytes, "{}", "broken", String.replace(bytes, "exact", "wrong")] do
      Agent.update(c.pid, &Map.put(&1, Memory.scope(other), bad))
      assert {:error, :invalid_document} = Memory.list(other)
      assert {:error, :invalid_document} = Memory.record(other, source, attrs)
    end

    assert :ok = Memory.forget(c.m, "policy", row["entry_id"])
    assert :ok = Memory.prune(c.m)
    assert {:error, :withdrawn} = Memory.record(c.m, source, attrs)
    assert {:ok, []} = Memory.list(c.m)
  end

  describe "a v1 document written before continuity" do
    setup %{pid: pid} do
      # Captured from 84725c8 with the same transact/3 adapter. Agent
      # 'press' corrected format from first to second and forgot third.
      # Re-encoding with today's writer would hide a format change.
      bytes = File.read!("test/fixtures/agent_memory/v1.json")
      %{"version" => 1, "scope" => scope} = JSON.decode!(bytes)
      Agent.update(pid, &Map.put(&1, scope, bytes))
      opts = [backend: {Store, pid}, scope: {:agent, "press"}]
      {:ok, reader} = Memory.new([access: :read_only] ++ opts)
      %{legacy: bytes, scope: scope, named: opts, reader: reader}
    end

    test "reads preserve exact bytes, named scope and both retirement markers", c do
      assert Memory.scope(c.reader) == c.scope

      assert {:ok, [%{"entry_id" => "second", "excerpt" => "Use quartz"}]} =
               Memory.recall(c.reader, ["format"])

      assert {:error, :not_found} = Memory.recall(c.reader, ["retired"])
      assert {:error, :read_only} = Memory.forget(c.reader, "format", "second")
      assert {:ok, other} = Memory.new(Keyword.put(c.named, :scope, {:principal, "press"}))
      assert {:ok, []} = Memory.list(other)
      assert Agent.get(c.pid, &Map.fetch!(&1, c.scope)) == c.legacy

      assert {:ok, writer} = Memory.new(c.named)
      assert :ok = Memory.forget(writer, "format", "second")

      for {key, id} <- [{"format", "first"}, {"format", "second"}, {"retired", "third"}] do
        entry = Entry.new(:user, %{"text" => "Delayed"}, id: id)

        assert {:error, :withdrawn} =
                 Memory.record(writer, {"decisions", entry}, %{key: key, excerpt: "Delayed"})
      end

      assert {:ok, []} = Memory.list(c.reader)
    end

    @tag :tmp_dir
    @tag :capture_log
    test "required read-only inputs keep the reduced catalog before and after opt-in", c do
      host = Host.setup_host(c)
      base = Harness.new(tools: [Lemieux.Tools.Read])
      authorize = fn id -> {:ok, id, "one", nil} end

      for key <- ["format", "retired"], mode <- [:legacy, :combined] do
        inputs = [
          mode: :project,
          memory: c.reader,
          recall_keys: [key],
          required: true,
          access: :read_only,
          context_only: true
        ]

        extension =
          if mode == :legacy,
            do: {AgentMemory, inputs},
            else: {Continuity, authorize: authorize, agent_memory: inputs}

        {session, provider} =
          Host.open(host, Host.answers(1),
            id: "#{mode}-#{key}",
            base: base,
            extensions: [extension]
          )

        assert Enum.map(Session.catalog(session), &Tool.name/1) == ["read"]
        assert {:ok, result} = Session.await(session, host.task)

        if key == "format" do
          assert result.stop_reason == :stop
          assert [request] = Scripted.requests(provider)
          assert Enum.map(request.tools, &Tool.name/1) == ["read"]
          assert [block] = Host.injected(request)
          assert block =~ "Use quartz" and block =~ "second"
        else
          assert result.stop_reason == :hook_failed
          assert Scripted.requests(provider) == []
        end

        GenServer.stop(session)
      end

      assert Agent.get(c.pid, &Map.fetch!(&1, c.scope)) == c.legacy
    end
  end
end
