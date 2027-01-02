defmodule Lemieux.Checkpoint.PreviewTest do
  use ExUnit.Case, async: true
  import LemieuxTest.Paths, only: [write: 3]
  import LemieuxTest.CheckpointFixtures, only: [command_edit: 4]

  alias Lemieux.Checkpoint
  alias Lemieux.Checkpoint.Preview
  alias Lemieux.Environment

  @moduletag :tmp_dir
  setup {LemieuxTest.CheckpointFixtures, :workspace}

  defp edit(%{store: store, ctx: ctx}, path, value) do
    ctx = %{ctx | call_id: System.unique_integer([:positive]) |> to_string()}
    :ok = Checkpoint.capture(store, ctx, path, tool: "write")
    write(ctx.cwd, path, value)
    :ok = Checkpoint.record_after(store, ctx, path)
  end

  defp manifest(store) do
    Path.wildcard(Path.join(store, "**/*"))
    |> Enum.filter(&File.regular?/1)
    |> Map.new(&{&1, File.read!(&1)})
  end

  test "preview uses saved changes, lists later edits and exclusions, and makes no writes",
       context do
    %{store: store, work: work, ctx: ctx} = context
    write(work, "had.txt", "before")
    {:ok, 1} = Checkpoint.begin_turn(store, "s1")
    edit(context, "had.txt", "after")
    edit(context, "dir/new.txt", "first")
    edit(context, "later.txt", "written")
    write(work, "later.txt", "mine")
    write(work, "outside.txt", "unrelated")
    :ok = Checkpoint.mark_unrecorded(store, ctx, "outside", "skipped")
    before = manifest(store)
    assert {:ok, preview} = Preview.build(store, "s1", :undo, ctx.environment)

    assert [%{turn: 1, restored: ["had.txt"], deleted: ["dir/new.txt"]} = report] =
             preview.reports

    assert [%{path: "later.txt", reason: reason}] = report.conflicts
    assert reason =~ "changed since"
    assert [%{subject: "outside", reason: "skipped"}] = report.not_undone
    assert manifest(store) == before
    assert File.read!(Path.join(work, "had.txt")) == "after"

    assert {:ok, %{turn: 1, restored: ["had.txt"]}} =
             Preview.commit(store, "s1", preview, ctx.environment)

    assert File.read!(Path.join(work, "had.txt")) == "before"
    assert File.read!(Path.join(work, "later.txt")) == "mine"
    refute File.exists?(Path.join(work, "dir/new.txt"))
  end

  test "multi-turn previews name overlapping paths without falsely calling them conflicts",
       context do
    %{store: store, work: work, ctx: ctx} = context
    write(work, "common", "v0")

    for i <- 1..3 do
      assert {:ok, ^i} = Checkpoint.begin_turn(store, "s1")
      edit(context, "common", "v#{i}")
    end

    assert {:ok, [3, 2, 1]} = Preview.turns(store, "s1")
    assert {:ok, preview} = Preview.build(store, "s1", {:rewind, 2}, ctx.environment)

    assert [%{turn: 3, restored: ["common"]}, %{turn: 2, conflicts: [], recheck: ["common"]}] =
             preview.reports

    assert {:ok, [%{turn: 3}, %{turn: 2, next: 1}]} =
             Preview.commit(store, "s1", preview, ctx.environment)

    assert File.read!(Path.join(work, "common")) == "v1"
    assert {:ok, redo} = Preview.build(store, "s1", :redo, ctx.environment)
    assert [%{turn: 2, restored: ["common"]}] = redo.reports
    assert File.read!(Path.join(work, "common")) == "v1"
    assert {:ok, %{action: :redo, turn: 2}} = Preview.commit(store, "s1", redo, ctx.environment)
    assert File.read!(Path.join(work, "common")) == "v2"
    assert {:error, :stale_preview} = Preview.commit(store, "s1", redo, ctx.environment)
  end

  test "an intervening edit, new checkpoint or redo conflict cannot change the reviewed set",
       context do
    %{store: store, work: work, ctx: ctx} = context
    env = ctx.environment
    assert {:error, :nothing_to_undo} = Preview.build(store, "s1", :undo, env)
    assert {:error, :nothing_to_redo} = Preview.build(store, "s1", :redo, env)
    {:ok, 1} = Checkpoint.begin_turn(store, "s1")
    edit(context, "one", "one")
    {:ok, first} = Preview.build(store, "s1", :undo, env)
    {:ok, 2} = Checkpoint.begin_turn(store, "s1")
    edit(context, "two", "two")
    assert {:error, :stale_preview} = Preview.commit(store, "s1", first, env)
    {:ok, both} = Preview.build(store, "s1", {:rewind, 2}, env)
    write(work, "one", "my edit")
    assert {:error, :stale_preview} = Preview.commit(store, "s1", both, env)
    assert File.read!(Path.join(work, "two")) == "two"
    assert {:ok, %{turn: 2}} = Checkpoint.undo(store, "s1")
    {:ok, redo} = Preview.build(store, "s1", :redo, env)
    write(work, "two", "another edit")
    assert {:error, :stale_preview} = Preview.commit(store, "s1", redo, env)

    assert {:ok, %{reports: [%{conflicts: [%{path: "two"}]}]}} =
             Preview.build(store, "s1", :redo, env)

    assert File.read!(Path.join(work, "two")) == "another edit"
  end

  test "command snapshots come from the saved git window and exclude unrelated files", context do
    %{store: store, work: work, ctx: ctx} = context
    LemieuxTest.GitFixture.git(work, ["init", "-q"])
    write(work, "tracked", "original")
    command_edit(store, ctx, "tracked", "edited")
    write(work, "other", "another")

    assert {:ok, %{reports: [report]} = preview} =
             Preview.build(store, "s1", :undo, Environment.local())

    assert report.restored == ["tracked"]
    assert report.deleted == []
    assert report.commands?

    assert {:ok, %{restored: ["tracked"]}} =
             Preview.commit(store, "s1", preview, Environment.local())

    assert File.read!(Path.join(work, "other")) == "another"
  end
end
