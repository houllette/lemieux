defmodule Lemieux.Agent.Team.RecoveryTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Clock.Manual
  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Transcript
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  defp open(ctx, opts \\ []) do
    {parent, _} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir)

    worker =
      Scripted.new([Scripted.complete("original evidence"), Scripted.complete("new evidence")])

    opts = Keyword.put(opts, :providers, %{"researcher" => worker})
    attrs = %{"action" => "spawn", "name" => "facts", "task" => "Collect evidence"}
    assert {:ok, %{"session_id" => id}} = Team.command(parent, attrs, opts)

    assert {:ok, %{"members" => [%{"status" => "idle"}]}} =
             Team.command(parent, %{"action" => "wait"})

    %{parent: parent, worker: worker, opts: opts, child: id}
  end

  defp restart(ctx, run) do
    {:ok, server} = Team.lookup(ctx.runtime, Session.id(run.parent))
    ref = Process.monitor(server)
    id = SessionFixtures.stop(ctx, run.parent)
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}

    {:ok, parent} =
      Lemieux.resume_session(
        supervisor: ctx.runtime,
        resume: id,
        store: ctx.store,
        provider: Scripted.new([]),
        cwd: ctx.tmp_dir
      )

    parent
  end

  defp follow_up, do: %{"action" => "reopen", "name" => "facts", "task" => "Check it again"}

  test "reopening after a clean detach clears the archived finish time", ctx do
    run = open(ctx)
    assert :ok = Team.detach(run.parent)
    assert {:ok, %{"members" => [%{"finished_at" => timestamp}]}} = Team.roster(run.parent)
    assert {:ok, _, _} = DateTime.from_iso8601(timestamp)
    assert {:ok, _} = Team.command(run.parent, follow_up(), run.opts)

    assert {:ok, %{"members" => [%{"status" => "idle"} = member]}} =
             Team.command(run.parent, %{"action" => "wait"})

    assert member["session_id"] == run.child
    refute member["finished_at"]
    assert :ok = Team.stop(run.parent)
  end

  test "cold restart retains the board, requires a new brief, and restores a settled reader by exact identity",
       ctx do
    run = open(ctx)
    assert {:ok, %{"id" => team}} = Team.roster(run.parent)

    assert {:ok, _} =
             Team.command(run.parent, %{
               "action" => "message",
               "to" => "facts",
               "text" => "Check line 9"
             })

    parent = restart(ctx, run)

    assert {:ok, %{"status" => "interrupted", "id" => ^team}} =
             Team.command(parent, %{"action" => "status"})

    assert {:ok, %{"messages" => [%{"text" => "original evidence"}]}} =
             Team.command(parent, %{"action" => "inbox"})

    assert [_] = Scripted.requests(run.worker)
    assert {:error, :no_team} = Team.lookup(ctx.runtime, Session.id(parent))
    assert {:ok, %{"session_id" => child}} = Team.command(parent, follow_up(), run.opts)
    assert child == run.child

    assert {:ok, %{"members" => [%{"result" => "new evidence", "usage" => %{"requests" => 2}}]}} =
             Team.command(parent, %{"action" => "wait"})

    assert [_, request] = Scripted.requests(run.worker)

    assert Enum.any?(request.entries, fn e ->
             e.type == :assistant and
               Entry.content_text(e.payload["content"]) == "original evidence"
           end)

    assert Enum.any?(
             request.entries,
             &(&1.payload["source"] == "team" and &1.payload["text"] =~ "Check line 9")
           )

    assert {:ok, %{"id" => ^team, "messages" => messages}} = Team.snapshot(parent)
    assert length(messages) == 3
    assert :ok = Team.stop(parent)
    assert {:error, :no_recoverable_team} = Team.command(parent, follow_up(), run.opts)
  end

  test "a matching name cannot restore a different provider or evade fresh authorization", ctx do
    run = open(ctx)
    parent = restart(ctx, run)
    changed = %{"profiles" => %{"researcher" => %{"model" => "different:model"}}}
    opts = Keyword.put(run.opts, :settings, changed)
    assert {:error, :profile_changed} = Team.command(parent, follow_up(), opts)
    assert [_] = Scripted.requests(run.worker)
    refute match?({:ok, _}, Lemieux.session(ctx.runtime, run.child))
    assert {:error, :no_team} = Team.lookup(ctx.runtime, Session.id(parent))
    assert {:ok, _} = Team.command(parent, follow_up(), run.opts)

    assert {:ok, %{"members" => [%{"result" => "new evidence"}]}} =
             Team.command(parent, %{"action" => "wait"})

    assert :ok = Team.stop(parent)
  end

  test "a fork never follows the source team's ids", ctx do
    run = open(ctx)
    source = Session.id(run.parent)
    assert {:ok, fork_id} = Transcript.fork(ctx.store, source, nil)

    {:ok, fork} =
      Lemieux.resume_session(
        supervisor: ctx.runtime,
        resume: fork_id,
        store: ctx.store,
        provider: Scripted.new([])
      )

    assert {:error, :no_team} = Team.snapshot(fork)
    assert {:error, :no_recoverable_team} = Team.command(fork, follow_up(), run.opts)
    assert :ok = Team.stop(run.parent)
  end

  test "new activity on an archived child invalidates the lead's stored receipt", ctx do
    run = open(ctx)
    parent = restart(ctx, run)
    assert {:ok, _} = Store.read(ctx.store, run.child)

    {:ok, altered} =
      Lemieux.resume_session(
        supervisor: ctx.runtime,
        resume: run.child,
        store: ctx.store,
        provider: Scripted.new([]),
        cwd: ctx.tmp_dir
      )

    assert Session.tools(altered) == []
    assert {:ok, _} = Session.put_document(altered, "another.host", 0, %{"reason" => "changed"})
    SessionFixtures.stop(ctx, altered)
    assert {:error, :stale_member} = Team.command(parent, follow_up(), run.opts)
    assert [_] = Scripted.requests(run.worker)
  end

  test "an imported malformed roster grants nothing and does not crash human inspection", ctx do
    {parent, _} = SessionFixtures.start_session(ctx, [])

    invalid = %{
      "lead_id" => Session.id(parent),
      "id" => "bad",
      "mode" => "swarm",
      "members" => [%{}],
      "tasks" => [],
      "status" => "running"
    }

    assert {:ok, _} = Session.put_document(parent, "lemieux.team", 0, invalid)
    assert {:error, :no_team} = Team.snapshot(parent)
  end

  test "a member that times out cannot be reopened", ctx do
    clock = start_supervised!(Manual)
    run = open(ctx, clock: clock, settings: %{"timeout_ms" => 50})
    {:ok, pid} = Team.lookup(ctx.runtime, Session.id(run.parent))
    ref = Process.monitor(pid)
    Manual.advance(clock, 50)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert {:error, :no_recoverable_team} = Team.command(run.parent, follow_up(), run.opts)
  end
end
