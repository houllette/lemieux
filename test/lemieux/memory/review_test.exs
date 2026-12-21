defmodule Lemieux.Memory.ReviewTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Entry, Memory}
  alias Lemieux.Extensions.AgentMemory.Storage.Project
  alias Lemieux.Memory.Review

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    opts = [directory: dir, scope: {:agent, "press"}]
    {:ok, m} = Memory.new(opts)
    %{memory: m, opts: opts}
  end

  test "inspection is bounded, source linked and never records a proposal", c do
    m = c.memory
    older = save(m, "press.v1", "quartz", -600)
    current = save(m, "press.v2", "amber", -60)
    alias_row = save(m, "format", "amber")
    assert {:ok, before} = Memory.list(m)
    assert {:ok, proposals} = Review.propose(m, stale_after_seconds: 300)
    assert %{kind: :stale, retire: ^older, keep: nil} = Enum.find(proposals, &(&1.kind == :stale))

    assert %{kind: :conflict, retire: ^older, keep: ^current} =
             Enum.find(proposals, &(&1.kind == :conflict))

    assert %{kind: :duplicate, retire: ^current, keep: ^alias_row} =
             Enum.find(proposals, &(&1.kind == :duplicate))

    assert {:ok, ^before} = Memory.list(m)
    assert {:error, :invalid_budget} = Review.propose(m, max_tokens: 1)
    assert {:error, :invalid_budget} = Review.propose(m, max_cost_usd: 1)
    assert {:ok, [_]} = Review.propose(m, limit: 1)
    {:ok, slow} = Memory.new(c.opts ++ [authorize: fn _, _, _ -> Process.sleep(:infinity) end])
    assert {:error, :timeout} = Review.propose(slow, timeout_ms: 30)
  end

  test "both cited revisions and current authority must survive review", c do
    m = c.memory
    save(m, "old", "quartz", -60)
    keep = save(m, "new", "quartz")
    {:ok, [proposal]} = Review.propose(m)

    {:ok, denied} =
      Memory.new(
        c.opts ++
          [
            authorize: fn
              :forget, _, _ -> :deny
              _, _, _ -> :allow
            end
          ]
      )

    assert {:error, :unauthorized} = Review.approve(denied, proposal)

    {:ok, hidden} =
      Memory.new(
        c.opts ++
          [
            authorize: fn
              :recall, "new", _ -> :deny
              _, _, _ -> :allow
            end
          ]
      )

    assert {:ok, []} = Review.propose(hidden)
    assert {:error, :unauthorized} = Review.approve(hidden, proposal)
    {:ok, other} = Memory.new(Keyword.put(c.opts, :scope, {:principal, "press"}))
    assert {:error, :invalid_proposal} = Review.approve(other, proposal)
    assert :ok = Memory.forget(m, "new", keep["entry_id"])
    assert {:error, :conflict} = Review.approve(m, proposal)
    assert {:ok, [_]} = Memory.recall(m, ["old"])
  end

  test "interrupted approvals can retry and cannot withdraw a concurrent replacement", c do
    m = c.memory
    save(m, "old", "quartz", -60)
    keep = save(m, "new", "quartz")
    {:ok, [proposal]} = Review.propose(m)
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        send(parent, {:committed, Review.approve(m, proposal)})
        Process.sleep(:infinity)
      end)

    assert_receive {:committed, :ok}
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    {:ok, reopened} = Memory.new(c.opts)
    assert :ok = Review.approve(reopened, proposal)
    assert {:ok, [^keep]} = Memory.list(m)
    save(m, "old", "amber")
    assert {:error, :conflict} = Review.approve(m, proposal)
    assert {:ok, [%{"excerpt" => "amber"}]} = Memory.recall(m, ["old"])
  end

  test "a correction and approval cannot both commit", c do
    m = c.memory
    old = save(m, "old", "quartz", -60)
    keep = save(m, "new", "quartz")
    {:ok, [proposal]} = Review.propose(m)
    approve = fn -> Review.approve(m, proposal) end
    source = {"writer", user("amber", 0)}
    attrs = %{key: "old", excerpt: "amber", previous_entry_id: old["entry_id"]}
    correct = fn -> Memory.record(m, source, attrs) end

    task = Task.async(approve)
    result = correct.()

    case {Task.await(task), result} do
      {:ok, loser} ->
        assert_conflict(loser, correct)
        assert {:ok, [^keep]} = Memory.list(m)

      {loser, {:ok, %{"excerpt" => "amber"} = replacement}} ->
        assert_conflict(loser, approve)
        assert {:ok, [^replacement, ^keep]} = Memory.recall(m, ["old", "new"])
    end
  end

  test "retrying a busy approval cannot withdraw a later correction", c do
    m = c.memory
    old = save(m, "old", "quartz", -60)
    save(m, "new", "quartz")
    {:ok, [proposal]} = Review.propose(m)
    approve = fn -> Review.approve(m, proposal) end
    {:project, path} = m.target

    busy = Project.locked(path, fn -> approve |> Task.async() |> Task.await() end)
    assert {:error, :busy} = busy
    assert {:ok, [^old]} = Memory.recall(m, ["old"])
    attrs = %{key: "old", excerpt: "amber", previous_entry_id: old["entry_id"]}
    assert {:ok, replacement} = Memory.record(m, {"writer", user("amber", 0)}, attrs)
    assert_conflict(busy, approve)
    assert {:ok, [^replacement]} = Memory.recall(m, ["old"])
  end

  # The project writer can exhaust its bounded lock attempts before it
  # sees the other commit. After both attempts finish, the same request
  # must observe the changed revision. Never retry a successful write.
  defp assert_conflict({:error, :busy}, retry), do: assert({:error, :conflict} = retry.())
  defp assert_conflict(result, _retry), do: assert({:error, :conflict} = result)

  defp save(m, key, text, age \\ 0) do
    {:ok, row} = Memory.record(m, {"writer", user(text, age)}, %{key: key, excerpt: text})
    row
  end

  defp user(text, age),
    do: Entry.new(:user, %{"text" => text}, at: DateTime.add(DateTime.utc_now(), age))
end
