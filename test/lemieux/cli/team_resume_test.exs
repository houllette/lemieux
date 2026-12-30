defmodule Lemieux.CLI.TeamResumeTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.CLI.{Options, ProviderMux, Runtime}
  alias Lemieux.Conversation.Command
  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  setup ctx do
    File.mkdir_p!(Path.join(ctx.tmp_dir, ".git"))

    host = [
      supervisor: ctx.runtime,
      store: ctx.store,
      provider: Scripted.new([]),
      cwd: ctx.tmp_dir,
      state_dir: nil,
      interactive?: true
    ]

    %{host: host}
  end

  defp options(flags, config \\ "none") do
    {:ok, options} =
      Options.parse(["--config", config, "--no-sandbox", "--model", "test:lead" | flags],
        command: :tui
      )

    options
  end

  test "interactive resume respects a sitting's opt-out even for a recorded team",
       %{host: host} = ctx do
    for flag <- ~w(--no-team --no-delegate) do
      {:ok, first} = Runtime.start_session(options([]), host)
      assert "team_write" in Session.snapshot(first).tools
      id = SessionFixtures.stop(ctx, first)
      {:ok, restored} = Runtime.prepare(Runtime.resume_options(options([]), id), host)
      assert Command.Team in restored.harness.commands

      resumed = Runtime.resume_options(options([flag]), id)
      assert {:ok, prepared} = Runtime.prepare(resumed, host)
      refute Command.Team in prepared.harness.commands
      assert {:ok, session} = Runtime.start(prepared)
      refute "team" in Session.snapshot(session).tools
      refute "team_write" in Session.snapshot(session).tools
      GenServer.stop(session)
    end
  end

  test "a team request for one session never equips unrelated history", %{host: host} = ctx do
    for flag <- ~w(--team --swarm) do
      {:ok, first} = Runtime.start_session(options(["--no-team"]), host)
      id = SessionFixtures.stop(ctx, first)
      resumed = Runtime.resume_options(options([flag]), id)
      assert {:ok, session} = Runtime.start_session(resumed, host)
      refute "team" in Session.snapshot(session).tools
      GenServer.stop(session)
    end
  end

  test "a cold lead keeps its custom prompt and can explicitly reopen a settled reader", ctx do
    config = Path.join(ctx.tmp_dir, "config.json")
    profiles = %{"researcher" => %{"model" => "worker:evidence"}}
    File.write!(config, JSON.encode!(%{"teams" => %{"profiles" => profiles}}))
    File.chmod!(config, 0o600)

    {host, lead, _worker} = scripts(ctx, "spawn", "first report")
    {:ok, first} = Runtime.start_session(options(["--system", "Be precise."], config), host)
    assert {:ok, %{stop_reason: :stop}} = Session.await(first, "Start the investigation")

    assert {:ok,
            %{
              "members" => [
                %{"session_id" => child, "status" => "idle", "result" => "first report"}
              ]
            }} = Team.roster(first)

    assert Enum.map(Scripted.requests(lead), & &1.system) == List.duplicate("Be precise.", 3)
    {:ok, owner} = Team.lookup(ctx.runtime, Session.id(first))
    ref = Process.monitor(owner)
    id = SessionFixtures.stop(ctx, first)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}

    {host, lead, worker} = scripts(ctx, "reopen", "follow-up report")
    {:ok, resumed} = Runtime.start_session(options(["--resume", id], config), host)
    assert {:error, :no_team} = Team.lookup(ctx.runtime, id)
    assert Scripted.requests(worker) == []
    assert {:ok, %{stop_reason: :stop}} = Session.await(resumed, "Investigate further")

    assert {:ok, %{"members" => [%{"session_id" => ^child, "result" => "follow-up report"}]}} =
             Team.roster(resumed)

    assert Enum.map(Scripted.requests(lead), & &1.system) == List.duplicate("Be precise.", 3)
    assert [request] = Scripted.requests(worker)

    assert Enum.any?(request.entries, fn entry ->
             entry.type == :assistant and
               Entry.content_text(entry.payload["content"]) == "first report"
           end)

    assert :ok = Team.stop(resumed)
    GenServer.stop(resumed)
  end

  defp scripts(ctx, action, report) do
    args = %{"action" => action, "name" => "facts", "task" => "Investigate the boundary"}

    lead =
      Scripted.new([
        Scripted.tool_call(action, "team", args),
        Scripted.tool_call("wait-" <> action, "team", %{"action" => "wait"}),
        Scripted.complete("Checked")
      ])

    worker = Scripted.new([Scripted.complete(report)])
    provider = ProviderMux.new([{"worker", worker}], lead)
    {Keyword.merge(ctx.host, provider: provider, interactive?: false), lead, worker}
  end
end
