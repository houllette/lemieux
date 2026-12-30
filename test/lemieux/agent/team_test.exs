defmodule Lemieux.Agent.TeamTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  defp lead(ctx, opts \\ []) do
    {parent, _} = SessionFixtures.start_session(ctx, [], [cwd: ctx.tmp_dir] ++ opts)
    parent
  end

  defp launch(parent, name, provider, attrs \\ %{}) do
    opts = [providers: %{"researcher" => provider}]
    args = %{"action" => "spawn", "name" => name, "task" => "Investigate the contract"}
    Team.command(parent, Map.merge(args, attrs), opts)
  end

  defp settled(parent) do
    assert {:ok, result} = Team.command(parent, %{"action" => "wait", "until" => "idle"})
    result
  end

  test "a named specialist retains its own context and allowance for later assignments", ctx do
    parent = lead(ctx, job_limits: [max_requests: 2])
    provider = Scripted.new([Scripted.complete("version one"), Scripted.complete("revised")])
    assert {:error, :no_team} = Team.snapshot(parent)
    assert {:ok, %{"session_id" => id}} = launch(parent, "reader", provider)
    assert %{"members" => [%{"result" => "version one", "status" => "idle"}]} = settled(parent)

    assert {:ok, %{"session_id" => ^id}} =
             Team.command(parent, %{"action" => "assign", "name" => "reader", "task" => "Revise"})

    assert %{"members" => [%{"result" => "revised", "usage" => %{"requests" => 2}}]} =
             settled(parent)

    assert [first, last] = Scripted.requests(provider)
    assert Enum.map(first.tools, &Tool.name/1) == ["read", "grep", "glob", "team"]

    assert Enum.any?(last.entries, fn entry ->
             entry.type == :assistant and
               Lemieux.Entry.content_text(entry.payload["content"]) == "version one"
           end)

    assert Session.budget(parent).job.requests == 2
    assert {:ok, %{id: ^id}} = Team.inspect_member(parent, "reader", id)
    assert :ok = Team.stop(parent)
    assert :error = Lemieux.session(ctx.runtime, id)
  end

  test "lead loss stops a running member, including its provider task", ctx do
    parent = lead(ctx)
    test = self()

    provider =
      Scripted.new([
        fn _ ->
          send(test, {:active, self()})
          [{:delay, 60_000} | Scripted.complete("too late")]
        end
      ])

    assert {:ok, %{"session_id" => id}} = launch(parent, "worker", provider)
    assert_receive {:active, provider_task}
    assert {:ok, child} = Lemieux.session(ctx.runtime, id)
    session_monitor = Process.monitor(child)
    task_monitor = Process.monitor(provider_task)
    Process.exit(parent, :kill)
    assert_receive {:DOWN, ^session_monitor, :process, ^child, _}
    assert_receive {:DOWN, ^task_monitor, :process, ^provider_task, _}
  end
end
