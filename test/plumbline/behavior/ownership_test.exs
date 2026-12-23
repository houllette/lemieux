defmodule Lemieux.TranscriptOwnershipTest do
  use ExUnit.Case, async: true

  alias Lemieux.Store
  alias Lemieux.Store.JSONL

  @moduletag obligation: "transcript.ownership", tmp_dir: true

  @tag scenario: "active"
  test "a fresh store sees the writer's on-disk claim", %{tmp_dir: dir} do
    store = JSONL.new(dir)
    assert {:ok, lock} = Store.lock(store, "shared")
    assert {:error, {:locked, holder}} = Store.lock(JSONL.new(dir), "shared")
    assert holder["path"] == Path.join(dir, "shared.lock")
    assert :ok = Store.unlock(store, "shared", lock)
  end

  @tag scenario: "successor"
  test "a repeated unlock preserves the successor's claim", %{tmp_dir: dir} do
    store = JSONL.new(dir)
    assert {:ok, first} = Store.lock(store, "shared")
    assert :ok = Store.unlock(store, "shared", first)
    assert {:ok, second} = Store.lock(store, "shared")
    assert :ok = Store.unlock(store, "shared", first)
    assert {:error, {:locked, _}} = Store.lock(store, "shared")
    assert :ok = Store.unlock(store, "shared", second)
    refute File.exists?(Path.join(dir, "shared.lock"))
  end
end
