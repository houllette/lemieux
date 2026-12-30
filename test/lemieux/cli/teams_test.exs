defmodule Lemieux.CLI.TeamsTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Agent.Team.Delivery
  alias Lemieux.CLI.{Diagnostics, Options, Runtime, Teams}
  alias Lemieux.Conversation.Command
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias LemieuxTest.{Paths, SessionFixtures}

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

  defp swarm_config(ctx) do
    Paths.write_config(ctx.tmp_dir, %{
      "teams" => %{"mode" => "swarm", "member_model" => "role:small"}
    })
  end

  test "normal terminal and run sessions keep scouts without team grants, instructions or inboxes",
       ctx do
    File.mkdir_p!(Path.join(ctx.tmp_dir, ".git"))
    config = swarm_config(ctx)

    for command <- [:tui, :run],
        {path, flags} <- [{"none", []}, {config, []}, {config, ~w(--team-model other:tag:8b)}] do
      args = ["--config", path, "--no-sandbox", "--model", "test:lead" | flags]
      {:ok, options} = Options.parse(args, command: command)
      assert Teams.requested_mode(options) == nil

      assert {:ok, prepared} =
               Runtime.prepare(options, [interactive?: command == :tui] ++ host(ctx))

      assert "subagents" in names(prepared)
      refute "team" in names(prepared)
      refute "team_write" in names(prepared)
      refute Command.Team in prepared.harness.commands
      refute prepared.harness.system =~ "Lead a team"
      refute Enum.any?(Delivery.hooks([]), &(&1 in prepared.harness.hooks))

      assert %{"teams" => %{"enabled" => false}, "repository_scout" => %{"enabled" => true}} =
               Diagnostics.report(options, prepared)

      assert Scripted.requests(prepared.options[:provider]) == []
    end
  end

  test "the wizard can choose a fresh mode without activating Teams on ordinary sessions", ctx do
    config = swarm_config(ctx)

    {:ok, configured} = Options.parse(["--config", config])
    assert %{member: "role:small", mode: "swarm"} = Teams.setup(configured, [], false)

    flags = ~w(--no-sandbox --model test:lead --team --team-model other:tag:8b)
    {:ok, options} = Options.parse(["--config", config | flags])
    assert Teams.requested_mode(options) == "swarm"

    normal = Teams.ordinary_options(options)
    assert Teams.requested_mode(normal) == nil
    assert normal.given[:team_model] == "other:tag:8b"
    assert %{member: "other:tag:8b", mode: "swarm"} = Teams.setup(normal, [], false)

    selected = Teams.launch_options(normal, "orchestrated")
    assert Teams.requested_mode(selected) == "orchestrated"
    assert %{mode: "orchestrated"} = Teams.setup(selected, [], false)
    assert Teams.requested_mode(Teams.launch_options(normal, "swarm")) == "swarm"
    assert normal.config == options.config
    assert {:ok, prepared} = Runtime.prepare(selected, host(ctx))

    assert %{"mode" => "orchestrated", "member_model" => "other:tag:8b", "enabled" => true} =
             Diagnostics.report(selected, prepared)["teams"]

    {:ok, swarm} = Options.parse(~w(--config none --swarm))
    assert Teams.requested_mode(swarm) == "swarm"

    assert %{member: "auto", mode: "orchestrated"} =
             Teams.setup(Teams.ordinary_options(swarm), [], false)
  end

  test "enabling Teams in settings permits setup without activating the current session", ctx do
    config = Paths.write_config(ctx.tmp_dir, %{"teams" => true})
    {:ok, options} = Options.parse(["--config", config, "--no-sandbox", "--model", "test:lead"])
    assert %{member: "auto", mode: "orchestrated"} = Teams.setup(options, [], false)
    assert {:ok, prepared} = Runtime.prepare(options, host(ctx))
    refute "team" in names(prepared)

    for disabled <- [%{"teams" => false}, %{"disabled_extensions" => ["teams"]}] do
      config = Paths.write_config(ctx.tmp_dir, disabled)
      {:ok, options} = Options.parse(["--config", config])
      refute Teams.setup(options, [], false)
      assert {:error, _} = Options.parse(["--config", config, "--team"])
    end
  end

  test "a wizard cannot widen a suppressed or restricted catalog" do
    {:ok, disabled} = Options.parse(~w(--config none --no-team))
    assert Teams.ordinary_options(disabled).given[:team] == false
    refute Teams.setup(disabled, [], false)
    refute Teams.setup(Teams.launch_options(disabled, "swarm"), [], false)

    {:ok, options} = Options.parse(~w(--config none --team))
    refute Teams.setup(options, [teams: false], false)
    refute Teams.setup(options, [tools: []], false)
    refute Teams.setup(options, [hooks: []], false)
    refute Teams.setup(options, [], true)
  end

  test "a missing planning extension excludes the wizard even with an explicit launch", ctx do
    config = Paths.write_config(ctx.tmp_dir, %{"disabled_extensions" => ["planning"]})
    {:ok, options} = Options.parse(["--config", config, "--team"])
    refute Teams.setup(options, [], false)
  end

  test "an explicit request does not silently fall back when a host replaces the catalog", ctx do
    {:ok, options} = Options.parse(~w(--config none --team --no-sandbox --model test:lead))

    for override <- [[teams: false], [tools: [Lemieux.Tools.Read]]] do
      assert {:error, message} = Runtime.prepare(options, Keyword.merge(host(ctx), override))
      assert message =~ "--team"
    end
  end

  test "an explicit team grants tools before the first prompt without starting a coordinator",
       ctx do
    prepared = prepare(ctx, ~w(--team))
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
          prepare(ctx, ~w(--team), system: "exact", state_dir: nil)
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

    for flag <- ~w(--team --swarm) do
      assert {:error, _} = Options.parse(~w(--config none --elixir) ++ [flag])
      assert {:error, _} = Options.parse(~w(--config none --no-delegate) ++ [flag])
    end

    assert {:error, message} = Options.parse(~w(--config none --no-team --swarm))
    assert message =~ "--swarm"
  end
end
