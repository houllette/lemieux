defmodule Lemieux.Agent.Team.IntegrationGuardTest do
  # Serialize the Git-heavy fixtures. Writers and cancellation still race within each case.
  use ExUnit.Case, async: true, group: :team_worktrees

  alias Lemieux.Agent.Team.Workspace
  alias Lemieux.Jobs.Journal
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Writers.Worktree
  alias LemieuxTest.{GitFixture, TeamIntegrationJournal, WriterFixtures}

  @moduletag :tmp_dir

  setup_all do
    GitFixture.seed(%{"original.txt" => "original\n"})
  end

  setup {WriterFixtures, :workspace}

  test "cancelling before candidate population releases the allocated worktree", ctx do
    {server, integration} = begin_integration(ctx, "allocated")
    assert_receive {:recorded, worker, key, %{"path" => path}}
    assert File.dir?(path)
    assert :ok = Workspace.cancel(server)
    assert {:error, :cancelled} = Task.await(integration, :infinity)
    refute Process.alive?(worker)
    refute File.exists?(path)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    {Worktree, adapter} = ctx.workspace
    assert {:ok, %{value: %{"status" => "released"}}} = Journal.read(adapter.journal, key)
    assert :ok = Workspace.close(server)
  end

  test "a durable commit survives loss of the worker before any reply", ctx do
    {server, integration} = begin_integration(ctx, "integrated")
    assert_receive {:prepared, worker}
    assert_receive {:recorded, ^worker, key, %{"checks" => checks, "staged_checks" => staged}}
    assert :ok = Workspace.cancel(server)
    refute Process.alive?(worker)

    assert {:ok, %{"transaction_id" => ^key, "checks" => ^checks, "staged_checks" => ^staged}} =
             Task.await(integration, :infinity)

    assert File.read!(Path.join(ctx.root, "one.txt")) == "one"
    assert :ok = Workspace.close(server)
  end

  defp begin_integration(ctx, phase) do
    {:ok, server} =
      Workspace.start(
        owner: self(),
        parent: ctx.parent,
        directory: Path.join(ctx.tmp_dir, "team")
      )

    provider =
      Scripted.new([
        Scripted.tool_call("write", "write", %{"path" => "one.txt", "content" => "one"}),
        Scripted.complete("Ready.")
      ])

    {:ok, session} =
      Workspace.open(server, "one", ["one.txt"],
        id: Lemieux.ID.generate(),
        root_session_id: Session.id(ctx.parent),
        job_budget: Session.delegation_context(ctx.parent).job_budget,
        provider: provider,
        model: "test:member",
        tools: [Lemieux.Tools.Write]
      )

    assert {:ok, %{stop_reason: :stop}} = Session.await(session, "Write the file.")
    assert {:ok, %{"digest" => digest}} = Workspace.review(server, "one")
    :ok = TeamIntegrationJournal.observe(server, phase)

    integration =
      Task.async(fn -> Workspace.integrate(server, %{"one" => digest}, fn _ -> :ok end) end)

    TeamIntegrationJournal.candidate(1)
    {server, integration}
  end
end
