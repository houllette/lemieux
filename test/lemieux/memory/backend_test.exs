defmodule Lemieux.Memory.BackendTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Entry, Memory}
  alias Lemieux.Extensions.AgentMemory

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
end
