defmodule Lemieux.Extensions.CheckpointsSessionTest do
  # Undo through a real session: the tool runs in the session's tool task,
  # and a cancel kills that task, which is what the unit tests cannot show.
  use ExUnit.Case, async: true

  alias Lemieux.Checkpoint
  alias Lemieux.Checkpoint.Store, as: CheckpointStore
  alias Lemieux.Checkpoint.Window
  alias Lemieux.Extensions.Checkpoints
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Tools

  @moduletag :tmp_dir

  setup_all do
    LemieuxTest.GitFixture.seed(%{"tracked.txt" => "v0\n", "notes.txt" => "notes\n"})
  end

  setup %{tmp_dir: tmp_dir} = ctx do
    runtime = :"lemieux_checkpoints_session_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    work = LemieuxTest.GitFixture.checkout(ctx, "work")

    %{
      runtime: runtime,
      store: JSONL.new(Path.join(tmp_dir, "sessions")),
      checkpoints: Path.join(tmp_dir, "checkpoints"),
      work: work
    }
  end

  defp start(context, script) do
    {:ok, harness} =
      Harness.assemble(Harness.new(tools: [Tools.Write, Tools.Bash]), [
        {Checkpoints, dir: context.checkpoints, git: true}
      ])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: context.runtime,
        provider: Scripted.new(script),
        store: context.store,
        model: "test:model",
        subscriber: self(),
        harness: harness,
        cwd: context.work
      )

    session
  end

  defp read(context, name), do: File.read(Path.join(context.work, name))

  # A single output byte after the write is a barrier even if the shell's
  # output arrives in fragments. Hold the command open until cancellation.
  defp interrupt_after_write(context, session, call, expected) do
    id = Session.id(session)
    assert_receive {:lemieux, ^id, {:tool_call, %{id: ^call}}}
    assert_receive {:lemieux, ^id, {:tool_delta, %{call_id: ^call, text: "x"}}}
    assert read(context, "tracked.txt") == {:ok, expected}
    :ok = Session.cancel(session)
    assert_receive {:lemieux, ^id, {:finished, :cancelled}}
  end

  # The verifier's terminal repro: a turn that wrote a wanted file, then a turn
  # whose command was cancelled mid-run. /undo used to undo the earlier turn
  # (deleting the wanted file) and leave the cancelled command's damage.
  test "a cancelled command's changes are undone, and the turn before it is left alone",
       context do
    write = %{"path" => "hello.txt", "content" => "hello\n"}
    command = "rm notes.txt && printf 'cancelled\\n' > tracked.txt && printf x && sleep 60"

    session =
      start(context, [
        Scripted.tool_call("t1", "write", write),
        Scripted.complete("wrote hello.txt"),
        Scripted.tool_call("t2", "bash", %{"command" => command})
      ])

    id = Session.id(session)
    :ok = Session.prompt(session, "write hello")
    assert_receive {:lemieux, ^id, {:finished, :stop}}

    :ok = Session.prompt(session, "clean up")
    interrupt_after_write(context, session, "t2", "cancelled\n")

    assert {:ok, report} = Checkpoint.undo(context.checkpoints, id)
    assert report.turn == 2
    assert Enum.sort(report.restored) == ["notes.txt", "tracked.txt"]
    assert report.next == 1
    assert read(context, "notes.txt") == {:ok, "notes\n"}
    assert read(context, "tracked.txt") == {:ok, "v0\n"}
    assert read(context, "hello.txt") == {:ok, "hello\n"}
  end

  # After a cancel, a person's own fix made before the next prompt is theirs:
  # it used to fall inside the cancelled command's window and be reverted by
  # the next undo.
  test "a fix the person makes after a cancel is not undone with the next turn", context do
    command = "printf 'by the command\\n' > tracked.txt && printf x && sleep 60"

    session =
      start(context, [
        Scripted.tool_call("t1", "bash", %{"command" => command}),
        Scripted.tool_call("t2", "bash", %{"command" => "ls"}),
        Scripted.complete("listed")
      ])

    id = Session.id(session)
    :ok = Session.prompt(session, "go")
    interrupt_after_write(context, session, "t1", "by the command\n")

    # Apply the person's edit only after the cancelled command has its
    # after-tree. An absent window must fail too.
    turn = CheckpointStore.turn_dir(Path.join(context.checkpoints, id), 1)
    assert :ok = Window.await(turn, ExUnit.configuration()[:assert_receive_timeout])
    assert [%{"after" => %{"tree" => _}}] = Window.all(turn)
    File.write!(Path.join(context.work, "tracked.txt"), "the person's fix\n")

    :ok = Session.prompt(session, "list")
    assert_receive {:lemieux, ^id, {:finished, :stop}}

    # The newest turn ran only `ls`: nothing to put back, and it says so.
    assert {:ok, %{turn: 2, restored: [], deleted: [], next: 1}} =
             Checkpoint.undo(context.checkpoints, id)

    # The cancelled turn's file has the person's fix now: a conflict, kept.
    assert {:ok, %{turn: 1, restored: [], conflicts: [%{path: "tracked.txt"}]}} =
             Checkpoint.undo(context.checkpoints, id)

    assert read(context, "tracked.txt") == {:ok, "the person's fix\n"}
  end
end
