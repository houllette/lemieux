defmodule Lemieux.CLI.TUIStartupTest do
  use ExUnit.Case, async: true
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.State
  alias Lemieux.CLI.TUI, as: Host
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.TUI
  import Lemieux.TUI.TestSupport, only: [screen: 1]

  @moduletag :tmp_dir

  setup_all do
    # Both held handoffs use the suite's receive deadline. Validate the
    # bundled catalog once outside it, whichever test runs first.
    _ = LLMDB.providers()
    :ok
  end

  defmodule HeldExtension do
    @behaviour Lemieux.Extension
    import Kernel, except: [apply: 2]

    @impl true
    def init(opts) do
      send(opts[:owner], {:initializing, self()})

      receive do
        :continue -> {:ok, opts}
      end
    end

    @impl true
    def apply(harness, _opts), do: harness
  end

  defmodule HeldHistory do
    @behaviour Lemieux.Store

    @impl true
    def append({_, store}, id, entries), do: Lemieux.Store.append(store, id, entries)
    @impl true
    def read({_, store}, id), do: Lemieux.Store.read(store, id)
    @impl true
    def list_sessions({owner, store}) do
      send(owner, {:reading_history, self()})

      receive do
        :continue -> Lemieux.Store.list_sessions(store)
      end
    end
  end

  test "a stale picker can finish after the composer is ready", %{tmp_dir: dir} do
    {:ok, options} = Options.parse(["--config", "none", "--model", "test:model", "--no-delegate"])
    runtime = :"lmx_history_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    tasks = Lemieux.Supervisor.task_supervisor(runtime)
    store = JSONL.new(Path.join(dir, "sessions"))

    :ok =
      Lemieux.Store.append(store, "HISTORY", [Lemieux.Entry.new(:user, %{"text" => "previous"})])

    opts = [
      provider: Scripted.new([]),
      cwd: dir,
      store: {HeldHistory, {self(), store}},
      supervisor: runtime
    ]

    {:ok, app} =
      TUI.start_link(
        test_mode: {80, 24},
        name: nil,
        task_supervisor: tasks,
        start_async: fn app -> Host.prepare_start(options, opts, app, tasks) end
      )

    assert_receive {:reading_history, reader}
    assert :ok = LemieuxTest.Sync.state(app, &(&1.user_state.resume.startup_status == :ready))
    ready = :sys.get_state(app).user_state
    assert ready.resume.sessions == []

    assert %{text: "Load model catalog", status: "ok"} =
             Enum.find(ready.terminal.boot.steps, &(&1.id == :catalog))

    assert :ok =
             LemieuxTest.Sync.state(
               app,
               fn state ->
                 match?([%{id: "HISTORY"}], state.user_state.resume.sessions)
               end,
               fn -> send(reader, :continue) end
             )

    GenServer.stop(app)
    Runtime.stop_sessions(runtime)
  end

  test "--continue distinguishes failed history from a new workspace", %{tmp_dir: dir} do
    {:ok, options} = Options.parse(["--config", "none", "-c"], command: :tui)
    provider = Scripted.new([])
    File.mkdir!(Path.join(dir, "BAD.jsonl"))
    runtime = :"lmx_continue_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    tasks = Lemieux.Supervisor.task_supervisor(runtime)
    opts = [provider: provider, cwd: dir, store: JSONL.new(dir), supervisor: runtime]
    assert {:error, message} = Host.prepare_start(options, opts, self(), tasks)
    assert message =~ "could not read session history"
    assert Scripted.requests(provider) == []
    refute_received {:startup_step, :provider, _, _}
  end

  test "the real host surfaces each extension initialization and opens immediately when done", %{
    tmp_dir: dir
  } do
    File.mkdir_p!(Path.join(dir, ".git"))
    {:ok, options} = Options.parse(["--config", "none", "--model", "test:model", "--no-delegate"])
    runtime = :"lmx_startup_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    tasks = Lemieux.Supervisor.task_supervisor(runtime)
    owner = self()
    provider = Scripted.new([])

    {:ok, app} =
      TUI.start_link(
        test_mode: {80, 24},
        name: nil,
        task_supervisor: tasks,
        start_async: fn app ->
          Host.prepare_start(
            options,
            [
              provider: provider,
              cwd: dir,
              store: JSONL.new(Path.join(dir, "sessions")),
              state_dir: dir,
              supervisor: runtime,
              extensions: [{HeldExtension, owner: owner}]
            ],
            app,
            tasks
          )
        end
      )

    id = "extension:#{inspect(HeldExtension)}"

    send(assert_initializing(app, id), :continue)
    task = assert_initializing(app, id)
    startup = :sys.get_state(app).user_state.resume.initial_task.pid
    monitor = Process.monitor(startup)

    # Install the observer while the app is still responsive. If the startup
    # task is released first, the app can enter hydration and leave the
    # system message that installs the observer waiting behind it.
    :ok =
      LemieuxTest.Sync.state(app, &(&1.user_state.resume.startup_status == :ready), fn ->
        send(task, :continue)
      end)

    assert_receive {:DOWN, ^monitor, :process, ^startup, :normal}
    ready = :sys.get_state(app).user_state
    assert ready.resume.startup_status == :ready
    assert ready.overlay == nil
    assert Enum.find(ready.terminal.boot.steps, &(&1.id == id)).status == "ok"
    assert Enum.find(ready.terminal.boot.steps, &(&1.id == :screen)).status == "ok"
    GenServer.stop(app)
    Runtime.stop_sessions(runtime)
  end

  test "--base-url without --model preserves the configured model instead of switching to remembered or Ollama",
       %{tmp_dir: dir} do
    config_dir = Path.join(dir, "lmx")
    File.mkdir_p!(config_dir)
    config = Path.join(config_dir, "config.json")
    File.write!(config, JSON.encode!(%{"version" => 1}))
    File.chmod!(config, 0o600)

    :ok = State.remember_model(config_dir, "openai:gpt-4o-mini")

    {:ok, options} =
      Options.parse(
        ["--config", config, "--base-url", "https://gateway.example/v1", "--no-delegate"],
        command: :tui
      )

    options = put_in(options.host.state_dir, config_dir)

    runtime = :"lmx_base_url_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    tasks = Lemieux.Supervisor.task_supervisor(runtime)

    ollama = [
      get: fn _url ->
        {:ok, %{"models" => [%{"name" => "qwen3:8b", "modified_at" => "2026-01-01T00:00:00Z"}]}}
      end,
      post: fn _url, _body -> {:ok, %{"capabilities" => ["tools"]}} end
    ]

    mtplx = [get: fn _url -> {:error, :econnrefused} end]

    for env <- [%{"OPENAI_API_KEY" => "sk-test"}, %{}] do
      opts = [
        cwd: dir,
        store: JSONL.new(Path.join(dir, "sessions")),
        supervisor: runtime,
        env: env,
        ollama: ollama,
        mtplx: mtplx
      ]

      assert {:ok, session, ready} = Host.prepare_start(options, opts, self(), tasks)
      assert Session.info(session).model == Options.default_model()
      assert ready[:first_run] == nil
      Runtime.stop_session(session)
    end

    Runtime.stop_sessions(runtime)
  end

  defp assert_initializing(app, id) do
    assert_receive {:initializing, task}

    assert :ok =
             LemieuxTest.Sync.state(app, fn state ->
               Enum.any?(
                 state.user_state.terminal.boot.steps,
                 &(&1.id == id and &1.status == "busy")
               )
             end)

    state = :sys.get_state(app).user_state
    assert state.resume.startup_status == :loading
    assert screen(state) =~ "Initialize #{inspect(HeldExtension)}"
    assert Enum.any?(state.terminal.boot.steps, &(&1.id == :screen and &1.status == "busy"))
    task
  end
end
