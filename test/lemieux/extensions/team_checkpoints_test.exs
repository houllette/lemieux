defmodule Lemieux.Extensions.TeamCheckpointsTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Checkpoint
  alias Lemieux.Extensions.{Checkpoints, Verify}
  alias Lemieux.Extensions.Team, as: Teams
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias Lemieux.Tool.Override
  alias Lemieux.Tools
  alias LemieuxTest.{CheckpointFixtures, GitFixture, SessionFixtures}

  @moduletag :tmp_dir

  setup_all do
    GitFixture.seed(%{"tracked.txt" => "original\n"})
  end

  setup {CheckpointFixtures, :repository}

  defp start(ctx, script, git? \\ true) do
    writer =
      Scripted.new([
        Scripted.tool_call("write", "write", %{"path" => "notes.txt", "content" => "notes\n"}),
        Scripted.complete("Added notes.txt.")
      ])

    team = [
      providers: %{"writer" => writer},
      workspace: [directory: Path.join(ctx.tmp_dir, "teams")]
    ]

    {:ok, harness} =
      Harness.assemble(Harness.new(tools: [Tools.Read, Tools.Write, Tools.Edit]), [
        {Teams, team},
        {Checkpoints, dir: ctx.checkpoints, git: git?},
        {Verify,
         command: "printf 'check\\n' >> checked.txt", checkpoints: if(git?, do: ctx.checkpoints)}
      ])

    {parent, _} =
      SessionFixtures.start_session(ctx, script, harness: harness, cwd: ctx.work)

    parent
  end

  defp prepare do
    [
      Scripted.tool_call("open", "team_write", %{
        "action" => "spawn",
        "task" => "Create notes.",
        "name" => "docs",
        "paths" => ["notes.txt"]
      }),
      Scripted.tool_call("wait", "team", %{"action" => "wait", "until" => "idle"}),
      Scripted.tool_call("review", "team", %{"action" => "review", "name" => "docs"})
    ]
  end

  defp integrate(digest),
    do: %{"action" => "integrate", "digests" => [%{"name" => "docs", "digest" => digest}]}

  defp results(entries) do
    for %{type: :tool_result, payload: payload} <- entries,
        into: %{},
        do: {payload["call_id"], payload}
  end

  defp accept(request) do
    %{"review" => %{"output" => output}} = results(request.entries)
    %{"digest" => digest} = JSON.decode!(output)
    Scripted.tool_call("accept", "team_write", integrate(digest))
  end

  test "only integration changes the lead checkout, runs verification and participates in undo",
       ctx do
    parent = start(ctx, prepare() ++ [&accept/1, Scripted.complete("Done.")])
    id = Session.id(parent)
    File.write!(Path.join(ctx.work, "tracked.txt"), "existing work\n")
    assert {:ok, %{stop_reason: :stop}} = Session.await(parent, "Delegate the notes.")
    calls = results(Session.snapshot(parent).entries)
    assert calls["accept"]["error"] == false
    assert calls["accept"]["metadata"]["workspace_changes"] == ["notes.txt"]

    assert {:ok, %{"accept" => %{"status" => "changed"}} = effects} =
             Checkpoint.effects(ctx.checkpoints, id, Map.keys(calls))

    assert Map.keys(effects) == ["accept"]
    assert {:ok, %{last: %{"status" => "passed"}}} = Verify.status(parent)
    assert File.read!(Path.join(ctx.work, "checked.txt")) == "check\n"
    assert File.read!(Path.join(ctx.work, "notes.txt")) == "notes\n"
    assert {:ok, report} = Checkpoint.undo(ctx.checkpoints, id)
    assert Enum.sort(report.deleted) == ["checked.txt", "notes.txt"]
    assert File.read!(Path.join(ctx.work, "tracked.txt")) == "existing work\n"
    assert :ok = Team.stop(parent)
    SessionFixtures.stop(ctx, parent)
  end

  test "verification uses the exact declared paths without Git checkpoints", ctx do
    parent = start(ctx, prepare() ++ [&accept/1, Scripted.complete("Done.")], false)
    assert {:ok, %{stop_reason: :stop}} = Session.await(parent, "Delegate the notes.")
    assert {:ok, %{last: %{"status" => "passed", "changes" => [change]}}} = Verify.status(parent)
    assert change == %{"call_id" => "accept", "paths" => ["notes.txt"], "status" => "declared"}
    assert {:ok, []} = Checkpoint.list(ctx.checkpoints, Session.id(parent))
    assert :ok = Team.stop(parent)
    SessionFixtures.stop(ctx, parent)
  end

  test "the lead gets a chance to review a writer before calling an isolated report done", ctx do
    [open, wait, review] = prepare()

    script = [
      open,
      wait,
      Scripted.complete("I changed notes.txt."),
      review,
      &accept/1,
      Scripted.complete("Integrated.")
    ]

    parent = start(ctx, script)
    assert {:ok, %{stop_reason: :stop, text: "Integrated."}} = Session.await(parent, "Add notes.")
    assert File.read!(Path.join(ctx.work, "notes.txt")) == "notes\n"

    assert Enum.any?(Session.snapshot(parent).entries, fn entry ->
             entry.payload["stop_hook"] == true and entry.payload["text"] =~ "docs" and
               entry.payload["text"] =~ "isolated"
           end)

    assert :ok = Team.stop(parent)
    SessionFixtures.stop(ctx, parent)
  end

  test "a refused digest leaves the lead unchanged and a compact retry still declares its edits",
       ctx do
    reject = Scripted.tool_call("refuse", "team_write", integrate("stale"))
    parent = start(ctx, prepare() ++ [reject, Scripted.complete("Declined.")])
    id = Session.id(parent)
    assert {:ok, %{stop_reason: :stop}} = Session.await(parent, "Check the notes.")
    calls = results(Session.snapshot(parent).entries)
    assert calls["refuse"]["error"]
    refute calls["refuse"]["metadata"]["workspace_changes"]

    assert {:ok, %{"refuse" => %{"status" => "unchanged"}}} =
             Checkpoint.effects(ctx.checkpoints, id, ["refuse"])

    assert {:ok, %{last: %{"status" => "skipped"}}} = Verify.status(parent)
    refute File.exists?(Path.join(ctx.work, "checked.txt"))
    refute File.exists?(Path.join(ctx.work, "notes.txt"))

    %{"digest" => digest} = JSON.decode!(calls["review"]["output"])
    {:ok, tool} = Tool.fetch(Session.tools(parent), "team_write")

    context = %{
      session: parent,
      session_id: id,
      cwd: ctx.work,
      call_id: "retry",
      tool_output_bytes: 128
    }

    assert {:ok, result} = Tool.invoke(tool, integrate(digest), context)
    assert result.structured_content == %{"recorded" => true}
    assert result.metadata["workspace_changes"] == ["notes.txt"]
    assert Tool.Result.limit(result, 128).metadata == result.metadata
    assert :ok = Team.stop(parent)
    SessionFixtures.stop(ctx, parent)
  end

  test "only this extension's own observation layer can be removed from an authority check",
       ctx do
    wrapped = Override.new!(Tools.Write, before: fn _, _ -> {:error, "restricted"} end)

    {:ok, harness} =
      Harness.assemble(Harness.new(tools: [wrapped, Tools.Edit]), [
        {Checkpoints, dir: ctx.checkpoints}
      ])

    [observed, edit] = harness.tools
    assert Checkpoints.unwrap(observed) == wrapped
    assert Checkpoints.unwrap(edit) == Tools.Edit
    assert Checkpoints.unwrap(Tools.Read) == Tools.Read
    fake = %{edit | before: wrapped.before}
    assert Checkpoints.unwrap(fake) == fake
    assert Checkpoints.unwrap(wrapped) == wrapped
  end

  test "a description override preserves the writer's checkpoint binding", ctx do
    {:ok, policy} = Team.Policy.new(workspace: [directory: ctx.tmp_dir])
    writer = %Teams.Tool{role: :writer, policy: policy}
    described = Override.new!(writer, description: "Write in isolation")

    {:ok, harness} =
      Harness.assemble(Harness.new(tools: [described]), [
        {Checkpoints, dir: ctx.checkpoints, git: true}
      ])

    [tool] = harness.tools
    assert Tool.description(tool) == "Write in isolation"
    assert tool.tool == %{writer | checkpoints: ctx.checkpoints}
  end

  test "invalid calls give the lead and each peer a usable correction within its role", ctx do
    provider = Scripted.new([Scripted.complete("Ready."), Scripted.complete("Ready.")])
    profiles = %{"researcher" => provider, "reviewer" => provider}
    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Teams, providers: profiles}])
    {parent, _} = SessionFixtures.start_session(ctx, [], harness: harness, cwd: ctx.work)
    {:ok, lead} = Tool.fetch(Session.tools(parent), "team")
    context = %{session: parent}
    spawn = %{"action" => "spawn", "task" => "Check a change."}

    assert {:error, missing} = Tool.invoke(lead, %{"action" => "status"}, context)
    assert missing =~ "no_team"
    assert missing =~ "spawn"
    assert missing =~ "task"
    assert {:error, invalid} = Tool.invoke(lead, Map.put(spawn, "name", "lead"), context)
    assert invalid =~ "invalid_name"
    assert invalid =~ "reserved"

    for profile <- Map.keys(profiles) do
      assert {:ok, %{structured_content: %{"session_id" => id}}} =
               Tool.invoke(lead, Map.put(spawn, "profile", profile), context)

      assert {:ok, _} = Team.command(parent, %{"action" => "wait", "until" => "idle"})
      assert {:ok, child} = Lemieux.session(ctx.runtime, id)
      {:ok, peer} = Tool.fetch(Session.tools(child), "team")
      assert {:error, bad} = Tool.invoke(peer, %{"action" => "message"}, %{session: child})
      assert bad =~ "invalid_message"
      assert bad =~ ~s("to":"lead")
      assert bad =~ ~s("text")
      if profile == "researcher", do: assert(bad =~ "exactly one of to or topic")
      wrong = %{"action" => "message", "to" => "lead", "content" => "Hello"}
      assert {:error, correction} = Tool.invoke(peer, wrong, %{session: child})
      assert correction =~ ~s("text")
      assert {:error, denied} = Tool.invoke(peer, spawn, %{session: child})
      refute denied =~ "spawn"
    end

    assert {:error, message} = Tool.invoke(lead, %{"action" => "message"}, context)
    assert message =~ ~s("topic":"team")
    assert :ok = Team.stop(parent)
    SessionFixtures.stop(ctx, parent)
  end
end
