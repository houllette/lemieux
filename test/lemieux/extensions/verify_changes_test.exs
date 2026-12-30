defmodule Lemieux.Extensions.VerifyChangesTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.Checkpoints
  alias Lemieux.Extensions.Verify
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir

  setup_all do
    LemieuxTest.GitFixture.seed(%{"tracked.txt" => "original\n"})
  end

  setup {LemieuxTest.CheckpointFixtures, :repository}

  defp run(ctx, calls, opts \\ []) do
    {:ok, harness} =
      Harness.assemble(Harness.new(hooks: Map.get(ctx, :hooks, [])), [
        {Checkpoints, dir: ctx.checkpoints, git: true},
        {Verify,
         Keyword.merge(
           [checkpoints: ctx.checkpoints, command: "printf checked >> check.log"],
           opts
         )}
      ])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: ctx.runtime,
        store: ctx.store,
        provider: Scripted.new(calls ++ [Scripted.complete("Done.")]),
        model: "test:verify",
        cwd: ctx.work,
        harness: harness
      )

    assert {:ok, %{stop_reason: :stop}} = Lemieux.Testing.prompt(session, "do the task")
    assert {:ok, status} = Verify.status(session)
    {session, status.last}
  end

  test "shell changes trigger verification even when the command exits nonzero", ctx do
    {_session, last} =
      run(ctx, [
        Scripted.tool_call("shell", "bash", %{"command" => "printf changed > tracked.txt; exit 1"})
      ])

    assert File.read!(Path.join(ctx.work, "check.log")) == "checked"
    assert last["status"] == "passed"
    assert [%{"call_id" => "shell", "paths" => ["tracked.txt"]}] = last["changes"]
  end

  test "read-only commands and unchanged writes do not run the check", ctx do
    {_session, last} =
      run(ctx, [
        Scripted.tool_call("read", "bash", %{"command" => "cat tracked.txt"}),
        Scripted.tool_call("seen", "read", %{"path" => "tracked.txt"}),
        Scripted.tool_call("same", "write", %{"path" => "tracked.txt", "content" => "original\n"})
      ])

    refute File.exists?(Path.join(ctx.work, "check.log"))
    assert last["status"] == "skipped"
    assert last["reason"] == "no observed workspace changes"
  end

  test "invalid, denied and unavailable calls cannot change the workspace", ctx do
    hooks = [before_tool_call: fn _call, _context -> {:deny, "blocked"} end]

    {session, last} =
      run(Map.put(ctx, :hooks, hooks), [
        Scripted.invalid_tool_call("bad", "bash", "{"),
        Scripted.tool_call("blocked", "bash", %{"command" => "touch blocked"}),
        Scripted.tool_call("missing", "elixir", %{"code" => "1"})
      ])

    assert ["invalid_arguments", "denied", "unavailable"] ==
             for(
               entry <- Lemieux.Session.snapshot(session).entries,
               entry.type == :tool_result,
               do: entry.payload["outcome"]
             )

    assert last["status"] == "skipped"
    refute File.exists?(Path.join(ctx.work, "check.log"))
  end

  test "a rejected call cannot inherit an older command's changes under a reused ID", ctx do
    {session, first} =
      run(ctx, [
        Scripted.tool_call("same", "bash", %{"command" => "printf edited > tracked.txt"}),
        Scripted.complete("Changed."),
        Scripted.invalid_tool_call("same", "bash", "{")
      ])

    assert first["status"] == "passed"
    assert {:ok, %{stop_reason: :stop}} = Lemieux.Testing.prompt(session, "another request")
    assert {:ok, %{last: last}} = Verify.status(session)
    assert last["status"] == "skipped"
    assert last["changes"] == []
    assert last["unobserved"] == []
    assert File.read!(Path.join(ctx.work, "check.log")) == "checked"
  end

  test "an unobserved command names its tool and cause without quoting the command", ctx do
    # The checkout's tmp/ would still be inside a work tree.
    work = Path.join(System.tmp_dir!(), "lmx-observation-#{System.unique_integer([:positive])}")
    File.mkdir!(work)
    on_exit(fn -> File.rm_rf!(work) end)

    {_session, last} =
      run(%{ctx | work: work}, [
        Scripted.tool_call("read", "bash", %{"command" => "printf private"}),
        Scripted.tool_call("other", "bash", %{"command" => "pwd"})
      ])

    assert last["status"] == "unavailable"
    assert last["reason"] == "bash · outside a Git work tree"

    assert [%{"call_id" => "read", "cause" => "no_work_tree"}, %{"call_id" => "other"}] =
             last["unobserved"]

    refute inspect(last) =~ "private"
    refute File.exists?(Path.join(work, "check.log"))
  end

  test "disabled observation is distinct from a missing receipt and a task poll", ctx do
    call = Scripted.tool_call("shell", "bash", %{"command" => "pwd"})
    {_session, disabled} = run(ctx, [call], checkpoints: nil)
    assert disabled["reason"] == "bash · workspace checkpoints disabled"

    {_session, missing} = run(ctx, [call], checkpoints: Path.join(ctx.tmp_dir, "missing"))
    assert missing["reason"] == "bash · no workspace checkpoint recorded"

    poll = Scripted.tool_call("poll", "bash", %{"task_id" => "missing"})
    {_session, inspected} = run(ctx, [poll], checkpoints: nil)
    assert inspected["status"] == "skipped"
  end

  test "pre-existing dirty files are not attributed to a read-only command", ctx do
    File.write!(Path.join(ctx.work, "tracked.txt"), "person's change\n")
    {_session, last} = run(ctx, [Scripted.tool_call("read", "bash", %{"command" => "pwd"})])
    refute File.exists?(Path.join(ctx.work, "check.log"))
    assert last["status"] == "skipped"
  end

  test "no discovered command is visible as unavailable", ctx do
    {_session, last} =
      run(
        ctx,
        [
          Scripted.tool_call("write", "write", %{"path" => "new.txt", "content" => "changed"})
        ],
        command: :auto
      )

    assert last["status"] == "unavailable"
    assert last["reason"] == "no verification command configured or discovered"
    assert [%{"paths" => ["new.txt"]}] = last["changes"]
  end

  test "an exact check already passed after shell edits is recorded without repeating it", ctx do
    {_session, last} =
      run(ctx, [
        Scripted.tool_call("edit", "bash", %{"command" => "printf changed > tracked.txt"}),
        Scripted.tool_call("check", "bash", %{"command" => "printf checked >> check.log"})
      ])

    assert File.read!(Path.join(ctx.work, "check.log")) == "checked"
    assert last["status"] == "passed"
    assert last["source"] == "model"
  end

  test "a check followed by a mutation is checked again", ctx do
    {_session, last} =
      run(ctx, [
        Scripted.tool_call("check-and-edit", "bash", %{
          "command" => "printf checked >> check.log; printf changed > tracked.txt"
        })
      ])

    assert File.read!(Path.join(ctx.work, "check.log")) == "checkedchecked"
    assert last["status"] == "passed"
    refute last["source"] == "model"
  end
end
