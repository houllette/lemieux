defmodule Lemieux.CLI.TeamShutdownTest do
  use ExUnit.Case, async: true, group: :team_worktrees

  alias Lemieux.Agent.Team
  alias Lemieux.CLI.ConfigReload
  alias Lemieux.CLI.Runtime
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias LemieuxTest.{GitFixture, WriterFixtures}

  @moduletag :tmp_dir
  setup_all do
    GitFixture.seed(%{"original.txt" => "original\n"})
  end

  setup {WriterFixtures, :workspace}

  test "one-shot exit leaves an inspectable manifest for an unapplied writer", ctx do
    provider =
      Scripted.new([
        Scripted.tool_call("write", "write", %{"path" => "one.txt", "content" => "draft"}),
        Scripted.complete("Proposed a change.")
      ])

    dir = Path.join(ctx.tmp_dir, "teams")
    attrs = %{"action" => "spawn", "paths" => ["one.txt"], "task" => "Write a draft"}
    opts = [providers: %{"writer" => provider}, workspace: [directory: dir]]
    id = Session.id(ctx.parent)
    assert {:ok, _} = Team.command(ctx.parent, attrs, opts)

    assert {:ok, %{"members" => [%{"status" => "idle"}]}} =
             Team.command(ctx.parent, %{"action" => "wait"})

    assert {:error, :busy} = ConfigReload.restart_status(ctx.parent)
    assert :ok = Runtime.stop_session(ctx.parent)
    assert %{"id" => team, "members" => [%{"preserved_digest" => digest}]} = saved(ctx, id)
    assert File.exists?(Path.join([dir, team, "artifacts", digest <> ".manifest.json"]))
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert Lemieux.sessions(ctx.runtime) == []
  end

  test "screen shutdown drains members before the lead and retains a settled reader", ctx do
    id = Session.id(ctx.parent)
    provider = Scripted.new([Scripted.complete("Reviewed")])
    attrs = %{"action" => "spawn", "name" => "qa", "task" => "Investigate"}
    assert {:ok, _} = Team.command(ctx.parent, attrs, providers: %{"researcher" => provider})

    assert {:ok, %{"members" => [%{"status" => "idle", "receipt" => receipt}]}} =
             Team.command(ctx.parent, %{"action" => "wait"})

    assert :ok = Runtime.stop_sessions(ctx.runtime)

    assert %{
             "status" => "interrupted",
             "members" => [%{"status" => "interrupted", "receipt" => ^receipt}],
             "tasks" => [%{"status" => "reported"}]
           } = saved(ctx, id)

    assert Lemieux.sessions(ctx.runtime) == []
  end

  defp saved(ctx, id) do
    {:ok, entries} = Store.read(ctx.store, id)

    Enum.find_value(Enum.reverse(entries), fn
      %{type: :extension_state, payload: %{"namespace" => "lemieux.team", "value" => value}} ->
        value

      _ ->
        nil
    end)
  end
end
