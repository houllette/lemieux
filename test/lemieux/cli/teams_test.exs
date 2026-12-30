defmodule Lemieux.CLI.TeamsTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.CLI.{Diagnostics, Options, Runtime}
  alias Lemieux.Conversation.Command
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  defp host(ctx) do
    [
      cwd: ctx.tmp_dir,
      supervisor: ctx.runtime,
      store: ctx.store,
      provider: Scripted.new([]),
      state_dir: Path.join(ctx.tmp_dir, "state")
    ]
  end

  defp prepare(ctx, flags, overrides \\ []) do
    {:ok, options} = Options.parse(~w(--config none --no-sandbox) ++ flags)
    {:ok, prepared} = Runtime.prepare(options, Keyword.merge(host(ctx), overrides))
    prepared
  end

  defp names(prepared), do: Enum.map(prepared.harness.tools, &Tool.name/1)

  test "Teams are available before the first prompt and create no coordinator until used", ctx do
    prepared = prepare(ctx, [])
    assert "team" in names(prepared)
    assert prepared.harness.system =~ "Lead a team"
    assert Command.Team in prepared.harness.commands
    assert {:ok, session} = Runtime.start(prepared)
    assert {:error, :no_team} = Team.lookup(ctx.runtime, Session.id(session))
    assert Scripted.requests(prepared.options[:provider]) == []
    assert {:error, :no_team} = Team.snapshot(session)
    GenServer.stop(session)
  end

  test "a host or user can replace the prompt while keeping the team catalog", ctx do
    for prepared <- [
          prepare(ctx, ~w(--system exact --team), state_dir: nil),
          prepare(ctx, [], system: "exact", state_dir: nil)
        ] do
      assert prepared.harness.system == "exact"
      assert "team" in names(prepared)
    end
  end

  test "explicit operation and disabled delegation are discoverable before inference", ctx do
    for flags <- [~w(--team), ~w(--swarm)] do
      prepared = prepare(ctx, flags)
      assert "team" in names(prepared)
      assert prepared.harness.system =~ "The user requested a team"
      {:ok, options} = Options.parse(~w(--config none --no-sandbox) ++ flags)
      report = Diagnostics.report(options, prepared)
      assert report["teams"]["enabled"]
      assert report["teams"]["mode"] == if("--swarm" in flags, do: "swarm", else: "orchestrated")
    end

    for flags <- [~w(--no-team), ~w(--no-delegate), ~w(--elixir)] do
      refute "team" in names(prepare(ctx, flags))
    end

    refute "team" in names(prepare(ctx, [], tools: [Lemieux.Tools.Read]))
    refute "team" in names(prepare(ctx, [], teams: false))
    assert {:error, _} = Options.parse(~w(--config none --swarm), command: :acp)
    assert {:error, message} = Options.parse(~w(--config none --no-team --swarm))
    assert message =~ "--swarm"
  end
end
