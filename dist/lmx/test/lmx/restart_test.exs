defmodule Lmx.RestartTest do
  # The one-shot receipt and the launcher environment are process-wide.
  use ExUnit.Case, async: false

  alias Lemieux.CLI.{ConfigReload, Options}
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.TUI
  alias Lemieux.TUI.Updates
  alias Lmx.CLI

  @moduletag :tmp_dir
  @moduletag :unix

  setup %{tmp_dir: dir} do
    receipt = Path.join(dir, "restart")

    for {name, value} <- [
          {"LMX_INSTALL_HOME", dir},
          {"LMX_RELEASE_ROOT", dir},
          {"LMX_RESTART_FILE", receipt}
        ] do
      previous = System.get_env(name)
      System.put_env(name, value)

      on_exit(fn ->
        if previous, do: System.put_env(name, previous), else: System.delete_env(name)
      end)
    end

    %{receipt: receipt}
  end

  test "restart resumes the current chat without replaying team setup or its routing", ctx do
    for mode <- ["--team", "--swarm", "--swarm=false", "--no-team"] do
      flags = if mode == "--no-team", do: [mode], else: [mode, "--team-model", "test:reader"]
      assert {:ok, options} = Options.parse(~w(--config none) ++ flags, command: :tui)
      assert :ok = CLI.update_host(options).restart.(%{id: "after-new", cwd: ctx.tmp_dir})
      argv = ctx.receipt |> File.read!() |> JSON.decode!()
      assert {:ok, resumed} = Options.parse(Enum.drop(argv, -2), command: :tui)
      assert resumed.resume == "after-new"
      assert resumed.given[:team] == if(mode == "--no-team", do: false)
      refute Keyword.has_key?(resumed.given, :swarm)
      refute Keyword.has_key?(resumed.given, :team_model)
    end
  end

  test "restart handles every spelling of continue and preserves repeatable host options", ctx do
    for flags <- [~w(--continue=true), ~w(-c=true), ~w(-cc), ~w(-cm test:other)] do
      args =
        flags ++
          ~w(--config none --elixir=true --skill-dir=tui --skill-dir=--plugin --mouse=false)

      assert {:ok, options} = Options.parse(args, command: :tui)
      assert options.host.continue
      host = CLI.update_host(options)
      assert :ok = host.restart.(%{id: "current", cwd: ctx.tmp_dir})
      argv = ctx.receipt |> File.read!() |> JSON.decode!()
      assert {:ok, resumed} = Options.parse(Enum.drop(argv, -2), command: :tui)
      assert resumed.resume == "current"
      refute resumed.host.continue
      refute resumed.given[:model]
      refute resumed.given[:elixir]
      refute resumed.host.mouse
      assert resumed.skill_dirs == ["tui", "--plugin"]
    end
  end

  for mode <- [:config, :software, :both] do
    @mode mode
    test "#{mode} resumes the exact transcript under the new host options", ctx do
      dir = ctx.tmp_dir
      path = Path.join(dir, "custom settings.json")
      store = Path.join(dir, "original store")
      File.write!(path, JSON.encode!(%{"sessions_dir" => store, "notifications" => true}))
      File.chmod!(path, 0o600)
      args = ["--config", path, "--no-mouse", "--prompt", "only once", "-m", "test:original"]
      assert {:ok, options} = Options.parse(args, command: :tui)
      runtime = start_runtime()
      provider = Scripted.new([Scripted.complete("Remember this answer.")])

      opts = [
        supervisor: runtime,
        provider: provider,
        store: JSONL.new(store),
        model: "test:selected",
        cwd: dir,
        tools: []
      ]

      {:ok, session} = Lemieux.start_session(opts)
      assert {:ok, _} = Session.await(session, "only once")
      id = Session.id(session)
      original = messages(session)
      assert [{:user, _}, {:assistant, _}] = original
      # A most-recent-session lookup would now pick a different transcript.
      {:ok, other} = Lemieux.start_session(opts)
      refute Session.id(other) == id

      host = %{
        CLI.update_host(options)
        | check: fn -> flunk("unexpected network check") end
      }

      {:ok, _} = ConfigReload.start(session, self(), options, updates: host)

      {:ok, state} =
        TUI.mount(test_mode: {96, 24}, updates: host, start: fn -> {:ok, session} end)

      # Mount performs a native task lookup. Consume it before tearing down
      # the runtime that owns the registries being read by the worker.
      assert_receive {:tasks_result, ^session, _, :snapshot, {:ok, _}} = snapshot
      assert {:noreply, state, render?: false} = TUI.handle_info(snapshot, state)

      if @mode != :software do
        File.write!(path, JSON.encode!(%{"sessions_dir" => "moved", "notifications" => false}))
      end

      state = installed(state, @mode)
      assert Updates.request(state).status.update.phase == :restarting
      assert_received :restart_update
      assert :ok = Updates.stop(state)
      stop_supervised!(Lemieux.Supervisor)

      assert CLI.run([],
               configure: fn -> :ok end,
               native_loader: fn -> :ok end,
               runner: fn argv ->
                 assert ["-C", ^dir] = Enum.take(argv, -2)
                 assert {:ok, resumed} = Options.parse(Enum.drop(argv, -2), command: :tui)
                 assert resumed.resume == id
                 assert resumed.sessions_dir == store
                 assert resumed.config.path == path
                 assert resumed.config.settings["notifications"] == (@mode == :software)
                 refute resumed.host.mouse
                 refute resumed.given[:prompt]
                 refute resumed.given[:model]
                 verify_transcript(resumed, original)
                 :ok
               end
             ) == 0

      assert File.read!(ctx.receipt) == ""
      assert length(Scripted.requests(provider)) == 1
    end
  end

  defp start_runtime do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    __MODULE__
  end

  defp installed(state, :config), do: state

  defp installed(state, _mode) do
    state = put_in(state.status.update.phase, :check)
    Updates.result(state, {:installed, "2.0.0"})
  end

  defp verify_transcript(options, original) do
    provider = Scripted.new([])

    assert {:ok, session} =
             Lemieux.resume_session(
               supervisor: start_runtime(),
               resume: options.resume,
               provider: provider,
               store: JSONL.new(options.sessions_dir)
             )

    assert Session.id(session) == options.resume
    assert Session.info(session).model == "test:selected"
    assert messages(session) == original
    assert Scripted.requests(provider) == []
  end

  defp messages(session) do
    for entry <- Session.snapshot(session).entries,
        entry.type in [:user, :assistant],
        do: {entry.type, entry.payload}
  end
end
