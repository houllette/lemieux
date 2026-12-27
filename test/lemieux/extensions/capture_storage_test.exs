defmodule Lemieux.Extensions.Capture.StorageTest do
  use ExUnit.Case, async: true
  alias Lemieux.Contract
  alias Lemieux.Extensions.Capture.Storage
  @moduletag :tmp_dir

  test "unpublished capture files cannot poison history, but malformed committed records refuse",
       %{tmp_dir: root} do
    scope = Storage.scope(root)
    directory = Storage.directory(root, scope)
    File.mkdir_p!(directory)
    name = "capture_" <> String.duplicate("a", 64) <> ".json"
    partial = Path.join(directory, name <> ".partial-1")
    File.write!(partial, "{")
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
    partial = Path.join(directory, name <> ".partial-2")
    File.write!(partial, "{")
    assert :ok = Storage.prune_inputs(root, scope, 30, 10)
    assert File.read!(partial) == "{"
    File.write!(Path.join(directory, name), "{")
    assert {:error, :invalid_capture_checkpoint} = Storage.prune_inputs(root, scope, 30, 10)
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

    assert File.exists?(lock_path)
    holder = lock_path |> File.read!() |> JSON.decode!()
    guard = holder["process"] |> String.to_charlist() |> :erlang.list_to_pid()
    assert guard != pid
    guard_monitor = Process.monitor(guard)

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert_receive {:DOWN, ^guard_monitor, :process, ^guard, :normal}
    refute File.exists?(lock_path)
    assert :acquired = Storage.with_lock(root, scope, fn -> :acquired end)
  end
end
