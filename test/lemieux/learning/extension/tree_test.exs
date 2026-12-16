defmodule Lemieux.Learning.Extension.TreeTest do
  use ExUnit.Case, async: true

  alias Lemieux.Learning.Extension.Tree

  @moduletag :tmp_dir

  test "adding files to a frozen runtime does not recreate their parent directories", %{
    tmp_dir: dir
  } do
    source = Path.join(dir, "source")
    target = Path.join(dir, "target/runtime")
    File.mkdir_p!(Path.join(source, "ebin"))
    File.mkdir_p!(Path.join(source, "empty"))
    File.write!(Path.join(source, "ebin/first"), "first")
    File.chmod!(Path.join(source, "ebin/first"), 0o755)
    first = mkdir_calls(source, target)

    for i <- 1..20, do: File.write!(Path.join(source, "ebin/file#{i}"), "next")
    next = mkdir_calls(source, Path.join(dir, "second/runtime"))
    assert first > 0
    assert first == next
    assert {:ok, expected} = Tree.files(source)
    assert {:ok, ^expected} = Tree.files(Path.join(dir, "second/runtime"))

    assert :ok =
             Tree.copy(Path.join(source, "ebin/first"), Path.join(dir, "standalone/bin/first"))

    assert File.read!(Path.join(dir, "standalone/bin/first")) == "first"
  end

  # Count the worker's filesystem operations instead of timing a large build.
  # A trace session isolates this test from other copies running concurrently.
  defp mkdir_calls(source, target) do
    session = :trace.session_create(__MODULE__, self(), [])

    try do
      :trace.function(session, {:file, :make_dir, 1}, true, [])

      task =
        Task.async(fn ->
          :trace.process(session, self(), true, [:call])
          Tree.copy(source, target)
        end)

      assert :ok = Task.await(task)
      ref = :trace.delivered(session, task.pid)
      assert_receive {:trace_delivered, _, ^ref}
      count_calls(task.pid, 0)
    after
      :trace.session_destroy(session)
    end
  end

  defp count_calls(pid, count) do
    receive do
      {:trace, ^pid, :call, {:file, :make_dir, _args}} -> count_calls(pid, count + 1)
    after
      0 -> count
    end
  end
end
