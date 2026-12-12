defmodule Lemieux.Memory.ReviewTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Entry, Memory}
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
    save(m, "new", "quartz")
    {:ok, [proposal]} = Review.propose(m)
    task = Task.async(fn -> Review.approve(m, proposal) end)

    result =
      Memory.record(m, {"writer", user("amber", 0)}, %{
        key: "old",
        excerpt: "amber",
        previous_entry_id: old["entry_id"]
      })

    case Task.await(task) do
      :ok -> assert {:error, :conflict} = result
      {:error, :conflict} -> assert {:ok, %{"excerpt" => "amber"}} = result
    end
  end

  defp save(m, key, text, age \\ 0) do
    {:ok, row} = Memory.record(m, {"writer", user(text, age)}, %{key: key, excerpt: text})
    row
  end

  defp user(text, age),
    do: Entry.new(:user, %{"text" => text}, at: DateTime.add(DateTime.utc_now(), age))
end
