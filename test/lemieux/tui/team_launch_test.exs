defmodule Lemieux.TUI.TeamLaunchTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport, only: [command: 2, press: 2, type: 2, typed: 1]

  alias Lemieux.Agent.Team
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.TeamPlan
  alias Lemieux.CLI.TUI, as: Host
  alias Lemieux.Conversation.Command
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Tool
  alias Lemieux.TUI
  alias Lemieux.TUI.CatalogState
  alias LemieuxTest.SessionFixtures

  defmodule Catalog do
    @behaviour Lemieux.Provider

    @impl true
    defdelegate run(owner, request, emit), to: Scripted

    @impl true
    def available_models(_owner, _opts), do: ["other:chat"]

    @impl true
    def validate_model(_owner, "other:chat", tools) do
      case Tool.fetch(tools, "team") do
        {:ok, _} -> {:error, "This model cannot use Teams."}
        :error -> :ok
      end
    end

    def validate_model(_owner, _model, _tools), do: :ok
  end

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  setup do
    %{provider: Scripted.new([])}
  end

  defp options(flags) do
    {:ok, options} =
      Options.parse(["--config", "none", "--no-sandbox", "--model", "test:lead" | flags],
        command: :tui
      )

    options
  end

  defp host(ctx, flags) do
    opts = [
      supervisor: ctx.runtime,
      store: ctx.store,
      cwd: ctx.tmp_dir,
      state_dir: nil,
      provider: ctx.provider,
      interactive?: true
    ]

    tasks = Lemieux.Supervisor.task_supervisor(ctx.runtime)
    {:ok, session, ready} = Host.prepare_start(options(flags), opts, self(), tasks)
    {session, Keyword.put(ready, :first_run, nil)}
  end

  defp mount(ctx, flags) do
    {session, ready} = host(ctx, flags)

    # A late reply must leave the entire cancelled screen alone. Use a
    # fixed display clock so crossing the header's 250 ms scroll boundary
    # cannot legitimately replace its timer while the candidate starts.
    opts =
      Keyword.merge(ready,
        start: fn -> {:ok, session} end,
        test_mode: {100, 26},
        clock: fn -> 0 end
      )

    {:ok, state} = TUI.mount(opts)
    state
  end

  defp advance(state, steps), do: Enum.reduce(1..steps, state, fn _, s -> press(s, "enter") end)

  test "a listed lead that refuses team tools leaves the original session and brief intact",
       ctx do
    {Scripted, owner} = ctx.provider
    state = mount(%{ctx | provider: {Catalog, owner}}, ["--team", "--prompt", "Check search"])
    pending = state |> advance(4) |> type("other:chat") |> advance(3)
    token = pending.modal.launching
    assert_receive {:team_launch, ^token, result} = reply
    assert result == {:error, "This model cannot use Teams."}
    assert {:noreply, retry} = TUI.handle_info(reply, pending)
    assert retry.modal.review?
    assert retry.modal.notice =~ "This model cannot use Teams."
    refute retry.resume.busy?
    assert typed(retry) == "Check search"
    assert retry.session == state.session
    assert Lemieux.sessions(ctx.runtime) == [{Session.id(state.session), state.session}]
    assert {:ok, ids} = Store.list_sessions(ctx.store)
    assert [rejected] = ids -- [Session.id(state.session)]
    assert {:ok, entries} = Store.read(ctx.store, rejected)
    assert Enum.any?(entries, &TeamPlan.required_entry?/1)
    assert Scripted.requests(ctx.provider) == []
    Runtime.stop_session(state.session)
  end

  test "an unlisted active model can lead and cancelling before attachment stops the candidate",
       ctx do
    state = mount(ctx, ["--team", "--prompt", "Check search"])
    catalog = %{state.catalog | models: [], models_by_provider: %{}, discovered: []}
    state = %{state | catalog: CatalogState.prepare(catalog)}
    pending = advance(state, 7)
    token = pending.modal.launching
    cancelled = press(pending, "esc")
    assert_receive {:team_launch, ^token, {:ok, details, _, "Check search", _}} = reply
    lead = details.session
    assert Session.info(lead).model == "test:lead"
    ref = Process.monitor(lead)
    assert {:noreply, ^cancelled} = TUI.handle_info(reply, cancelled)
    assert_receive {:DOWN, ^ref, :process, ^lead, _}
    assert cancelled.session == state.session
    assert cancelled.modal == nil
    assert typed(cancelled) == "Check search"
    refute cancelled.resume.busy?
    assert Scripted.requests(ctx.provider) == []
    Runtime.stop_session(state.session)
  end

  test "a discovered daemon tag can lead a swarm without a provider listing", ctx do
    route = "ollama:local:27b"
    state = mount(ctx, ["--swarm", "--prompt", "Check search"])
    catalog = CatalogState.discover(state.catalog, [route], "test")
    pending = %{state | catalog: catalog} |> advance(4) |> type(route) |> advance(3)
    token = pending.modal.launching
    assert_receive {:team_launch, ^token, {:ok, details, _, _, _}}
    assert Session.info(details.session).model == route
    assert {:ok, %{spec: %{lead: ^route, mode: "swarm"}}} = TeamPlan.review(details.session)
    assert Scripted.requests(ctx.provider) == []
    Runtime.stop_session(details.session)
    Runtime.stop_session(state.session)
  end

  test "a regular session has scouts and an explicit setup route without granting team tools",
       ctx do
    state = mount(ctx, ["--team-model", "lead"])
    assert state.modal == nil
    assert state.resume.team_setup.member == "lead"
    assert Command.find(state.conversation.commands, "team") == Command.Team
    tools = Session.snapshot(state.session).tools
    assert "subagents" in tools
    refute "team" in tools
    refute "team_write" in tools
    assert %{modal: %{kind: :team_setup}} = command(state, "/team")
    assert {:error, :no_team} = Team.roster(state.session)
    assert Scripted.requests(ctx.provider) == []
    Runtime.stop_session(state.session)
  end

  test "an explicit startup goal is never staged as an ordinary first message", ctx do
    goal = "Investigate the empty search results"
    flags = ["--swarm", "--prompt", goal]
    opening = Host.opening_app(options(flags), [], [])
    refute opening[:prompt]
    assert opening[:team_request] == {"swarm", goal}
    state = mount(ctx, flags)
    assert %{kind: :team_setup} = state.modal
    assert state.history.queued == []
    refute "team" in Session.snapshot(state.session).tools
    cancelled = press(state, "esc")
    assert cancelled.modal == nil
    assert typed(cancelled) == goal
    assert {:noreply, ^cancelled} = TUI.handle_info(:continue_queued, cancelled)
    assert Scripted.requests(ctx.provider) == []
    Runtime.stop_session(state.session)
  end

  test "disabling Teams also withholds the wizard and slash command", ctx do
    state = mount(ctx, ["--no-team"])
    assert state.resume.team_setup == nil
    refute Command.find(state.conversation.commands, "team")
    assert state.modal == nil
    Runtime.stop_session(state.session)
  end
end
