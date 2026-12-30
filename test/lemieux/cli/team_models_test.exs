defmodule Lemieux.CLI.TeamModelsTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport, only: [command: 2, lmx_text: 1, tui: 1]

  alias Lemieux.Agent.Team
  alias Lemieux.CLI.{Diagnostics, Options, ProviderMux, Runtime, Teams}
  alias Lemieux.Conversation.Command.Team, as: TeamCommand
  alias Lemieux.Extensions.Team.Tool
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.TUI
  alias LemieuxTest.{Paths, SessionFixtures}

  defmodule Catalog do
    @behaviour Lemieux.Provider
    @impl true
    defdelegate run(agent, request, emit), to: Scripted
    @impl true
    def available_models(_agent, _opts), do: ~w(worker:small:local worker:offline)
    @impl true
    def validate_model(_agent, "worker:offline", _), do: {:error, :model_unavailable}
    def validate_model(_agent, _model, _), do: :ok
  end

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  defp options(ctx, settings, args) do
    config = Paths.write_config(ctx.tmp_dir, %{"teams" => settings})
    Options.parse(["--config", config, "--no-sandbox", "--model", "test:lead"] ++ args)
  end

  defp prepare(ctx, settings, args \\ [], script \\ []) do
    args = if settings == false, do: args, else: ["--team" | args]
    {:ok, opts} = options(ctx, settings, args)

    worker =
      {Scripted, agent} =
      Scripted.new([Scripted.complete("external"), Scripted.complete("still here")])

    direct = Scripted.new(script)
    provider = ProviderMux.new([{"worker", {Catalog, agent}}], direct)
    host = [provider: provider, supervisor: ctx.runtime, store: ctx.store, cwd: ctx.tmp_dir]
    {:ok, prepared} = Runtime.prepare(opts, host)
    {:ok, lead} = Runtime.start(prepared)
    team = Enum.find(Session.tools(lead), &match?(%Tool{role: :lead}, &1))

    %{
      lead: lead,
      runtime: ctx.runtime,
      team: team,
      worker: worker,
      direct: direct,
      prepared: prepared,
      options: opts
    }
  end

  defp launch(ctx, name, extras \\ %{}) do
    attrs =
      Map.merge(%{"action" => "spawn", "name" => name, "task" => "Inspect the contract"}, extras)

    assert {:ok, %{structured_content: %{"model" => model, "reasoning_effort" => effort}}} =
             Tool.run(ctx.team, attrs, %{session: ctx.lead})

    assert {:ok, %{"members" => members}} = Team.command(ctx.lead, %{"action" => "wait"})
    member = Enum.find(members, &(&1["name"] == name))
    assert member["model"] == model and member["reasoning_effort"] == effort
    member
  end

  test "selecting an advertised nested model changes only future members and requires no worker",
       ctx do
    ctx = prepare(ctx, %{}, [], [Scripted.complete("local")])
    assert Teams.models(ctx.lead) == %{lead: "test:lead", member: "auto"}
    assert :ok = Teams.select_model(ctx.lead, "worker:small:local")
    assert Teams.models(ctx.lead) == %{lead: "test:lead", member: "worker:small:local"}
    assert Scripted.requests(ctx.worker) == []
    assert {:error, :no_team} = Team.lookup(ctx.runtime, Session.id(ctx.lead))
    assert %{"model" => "worker:small:local", "session_id" => id} = launch(ctx, "first")
    assert :ok = Teams.select_model(ctx.lead, "lead")

    assert {:ok, _} =
             Team.command(ctx.lead, %{
               "action" => "assign",
               "name" => "first",
               "task" => "Confirm"
             })

    assert {:ok, %{"members" => [%{"session_id" => ^id, "model" => "worker:small:local"}]}} =
             Team.command(ctx.lead, %{"action" => "wait"})

    assert %{"model" => "test:lead"} = launch(ctx, "second")

    assert Enum.map(Scripted.requests(ctx.worker), & &1.model) ==
             List.duplicate("worker:small:local", 2)

    assert [%{model: "test:lead"}] = Scripted.requests(ctx.direct)
    assert :ok = Team.stop(ctx.lead)
    GenServer.stop(ctx.lead)
  end

  test "a manual selection is scoped to the live lead and rejects incompatible and unlisted routes",
       ctx do
    ctx = prepare(ctx, %{"member_model" => "worker:small:local"})
    assert Teams.models(ctx.lead).member == "worker:small:local"

    for spec <- ["worker:offline", "worker:missing", "not-qualified", "worker:@default"] do
      assert {:error, :model_unavailable} = Teams.select_model(ctx.lead, spec)
      assert Teams.models(ctx.lead).member == "worker:small:local"
    end

    assert :ok = Teams.select_model(ctx.lead, "lead")
    assert :ok = Teams.select_model(ctx.lead, "auto")
    assert Teams.models(ctx.lead).member == "auto"
    assert Scripted.requests(ctx.worker) == []
    {:ok, other} = Runtime.start(ctx.prepared)
    assert Teams.models(other).member == "worker:small:local"
    GenServer.stop(other)
    GenServer.stop(ctx.lead)
    assert {:error, :session_unavailable} = Teams.select_model(ctx.lead, "lead")
  end

  test "the command line overrides settings, explicit choices override role models and auto restores them",
       ctx do
    role = %{"model" => "test:lead", "tools" => []}
    settings = %{"member_model" => "lead", "profiles" => %{"special" => role}}
    ctx = prepare(ctx, settings, ~w(--team-model worker:small:local), [Scripted.complete("here")])

    assert Diagnostics.report(ctx.options, ctx.prepared)["teams"]["member_model"] ==
             "worker:small:local"

    assert %{"model" => "worker:small:local"} = launch(ctx, "one", %{"profile" => "special"})
    assert [request] = Scripted.requests(ctx.worker)
    assert Enum.map(request.tools, &Lemieux.Tool.name/1) == ["team"]
    assert :ok = Teams.select_model(ctx.lead, "auto")
    assert %{"model" => "test:lead"} = launch(ctx, "two", %{"profile" => "special"})
    assert :ok = Team.stop(ctx.lead)
    GenServer.stop(ctx.lead)
  end

  test "invalid choices and explicit opt-outs fail before inference", ctx do
    assert {:error, _} = options(ctx, %{"member_model" => "small"}, [])
    assert {:error, _} = options(ctx, %{}, ~w(--team-model unqualified))
    assert {:error, _} = options(ctx, %{}, ~w(--no-team --team-model worker:small))
    assert {:error, _} = options(ctx, false, ~w(--team-model worker:small))
    ctx = prepare(ctx, false)
    assert {:error, :teams_disabled} = Teams.select_model(ctx.lead, "lead")
    GenServer.stop(ctx.lead)
  end

  test "a running turn cannot be retargeted and a cancelled turn releases the choice", ctx do
    held = Scripted.delayed(:timer.minutes(1), Scripted.complete("late"))
    %{lead: session} = prepare(ctx, %{}, [], [held])
    assert :ok = Session.prompt(session, "begin")
    assert Session.snapshot(session).status == :busy
    assert {:error, :busy} = Teams.select_model(session, "lead")
    assert Teams.models(session).member == "auto"
    assert :ok = Session.cancel(session)
    assert_receive {:lemieux, _, {:finished, :cancelled}}
    assert :ok = Teams.select_model(session, "lead")
    GenServer.stop(session)
  end

  test "host-discovered models work in slash commands and still need provider approval", ctx do
    %{lead: session} = app = prepare(ctx, %{})
    assert {:error, :model_unavailable} = Teams.select_model(session, "worker:from-discovery")

    state =
      tui(
        session: session,
        id: Session.id(session),
        cwd: ctx.tmp_dir,
        commands: [TeamCommand],
        discovered_models: ["worker:from-discovery", "worker:offline"]
      )

    state = command(state, "/team model worker:from-discovery")
    assert_receive {:team_result, {^session, _, %{member: "worker:from-discovery"}}} = reply
    assert {:noreply, state} = TUI.handle_info(reply, state)
    command(state, "/team model worker:offline")
    assert_receive {:team_result, {^session, error}}
    assert error =~ "tool-capable"
    assert Teams.models(session).member == "worker:from-discovery"
    assert %{"model" => "worker:from-discovery"} = launch(app, "from-tag")
    assert [%{model: "worker:from-discovery"}] = Scripted.requests(app.worker)
    assert :ok = Team.stop(session)
    GenServer.stop(session)
  end

  test "the mounted command updates both selectors, ignores stale replies and never prompts",
       ctx do
    %{lead: session} = app = prepare(ctx, %{"member_model" => "lead"})

    assert {:ok, state} =
             TUI.mount(
               test_mode: {100, 28},
               harness: app.prepared.harness,
               start: fn -> {:ok, session} end,
               cwd: ctx.tmp_dir
             )

    assert state.session_view.team_models == %{lead: "test:lead", member: "lead"}
    state = command(state, "/team model worker:small:local")
    assert_receive {:team_result, {^session, confirmation, models}} = answer
    assert confirmation =~ "Existing members keep their models."
    assert models == %{lead: "test:lead", member: "worker:small:local"}
    assert {:noreply, state} = TUI.handle_info(answer, state)
    assert state.session_view.team_models == models
    assert lmx_text(state) =~ "New members · worker:small:local"
    stale = {:team_result, {self(), "another lead", %{models | member: "auto"}}}
    assert {:noreply, ^state} = TUI.handle_info(stale, state)

    state = command(state, "/team lead worker:small:local")
    assert_receive {:lemieux, _, {:model_changed, "test:lead", "worker:small:local"}} = event
    assert {:noreply, state} = TUI.handle_info(event, state)
    assert state.session_view.team_models == %{models | lead: "worker:small:local"}
    assert state.conversation.model == "worker:small:local"
    assert Scripted.requests(app.direct) == []
    assert Scripted.requests(app.worker) == []
    GenServer.stop(session)
  end
end
