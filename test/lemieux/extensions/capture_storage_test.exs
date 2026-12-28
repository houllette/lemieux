defmodule Lemieux.Extensions.Capture.StorageTest do
  use ExUnit.Case, async: true
  alias Lemieux.Contract
  alias Lemieux.Extensions.Capture.Storage
  alias LemieuxTest.Paths
  @moduletag :tmp_dir

  test "unpublished capture files cannot poison history, but malformed committed records refuse",
       %{tmp_dir: root} do
    scope = Storage.scope(root)
    directory = Storage.directory(root, scope)
    File.mkdir_p!(directory)
    name = "capture_" <> String.duplicate("a", 64) <> ".json"
    partial = Paths.file!(directory, name <> ".partial-1", "{")
    assert {:ok, []} = Storage.history(root, scope)
    assert File.read!(partial) == "{"
    File.write!(Path.join(directory, name), "{")
    assert {:error, :invalid_capture_record} = Storage.history(root, scope)
  end

  test "input pruning ignores unpublished files and refuses malformed committed checkpoints", %{
    tmp_dir: root
  } do
    scope = Storage.scope(root)
    directory = Storage.directory(root, scope)
    File.mkdir_p!(directory)
    name = "input_" <> String.duplicate("b", 64) <> ".json"
    partial = Paths.file!(directory, name <> ".partial-2", "{")
    assert :ok = Storage.prune_inputs(root, scope, 30, 10)
    assert File.read!(partial) == "{"
    File.write!(Path.join(directory, name), "{")
    assert {:error, :invalid_capture_checkpoint} = Storage.prune_inputs(root, scope, 30, 10)
  end

  test "new captures never replace conflicting bytes, but forgetting renews the cutoff", %{
    tmp_dir: root
  } do
    scope = Storage.scope(root)
    dir = Storage.directory(root, scope)
    name = "capture_" <> String.duplicate("c", 64) <> ".json"
    value = %{"message" => "first"}

    assert :ok = Storage.write(root, scope, name, value)
    assert :ok = Storage.write(root, scope, name, value)

    assert {:error, :capture_conflict} =
             Storage.write(root, scope, name, %{"message" => "second"})

    assert File.read!(Path.join(dir, name)) == JSON.encode!(value)
    assert [] == Path.wildcard(Path.join(dir, "*.partial-*"))

    Paths.file!(dir, "forgotten.json", "obsolete")
    assert :ok = Storage.forget(root, scope)
    assert {:ok, false} = Storage.current?(root, scope, ~U[2000-01-01 00:00:00Z])
    assert Enum.sort(File.ls!(dir)) == [".gitignore", "forgotten.json"]
  end

  test "a killed worker releases its capture lockfile via the claim guardian", %{tmp_dir: root} do
    scope = Storage.scope(root)
    lock_path = Path.join(root <> "-locks", Contract.digest(scope) <> ".lock")
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        Storage.with_lock(root, scope, fn ->
          send(parent, {:locked, self()})
          Process.sleep(:timer.minutes(1))
        end)
      end)

    assert_receive {:locked, ^pid}
    assert {:error, {:locked, _holder}} = Storage.with_lock(root, scope, fn -> :unexpected end)

    LemieuxTest.Sync.assert_lock_released_on_kill(pid, monitor, lock_path)
    assert :acquired = Storage.with_lock(root, scope, fn -> :acquired end)
  end
end
