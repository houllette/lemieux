defmodule Lemieux.CLITasksTest do
  use ExUnit.Case, async: true
  alias Lemieux.CLI.Tasks
  alias Lemieux.Extensions.Watches
  alias Lemieux.ID.Shorthand
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias LemieuxTest.SessionFixtures
  alias LemieuxTest.Sync
  alias LemieuxTest.TaskFixtures
  @moduletag :tmp_dir

  setup {TaskFixtures, :prepare}

  setup %{dir: dir} do
    %{store: JSONL.new(Path.join(dir, "sessions"))}
  end

  setup :start_command

  defp start_command(%{custom_session: true}), do: :ok

  defp start_command(ctx) do
    provider = TaskFixtures.command_provider("Working in the background.")
    session = TaskFixtures.start_session(ctx, provider)
    %{session: session, id: Session.id(session), provider: provider}
  end

  test "invalid deadlines and disconnected sessions cannot register or steer tasks", ctx do
    for invalid <- ["later", "0", "1h", "43201"] do
      assert {:error, :invalid_deadline} =
               Tasks.add(ctx.session, "github", %{"minutes" => invalid}, false)
    end

    assert {:ok, %{rows: []}} = Tasks.snapshot(ctx.session)
    assert Scripted.requests(ctx.provider) == []

    task = Task.async(fn -> :ok end)
    assert :ok = Task.await(task)
    assert {:error, :session_disconnected} = Tasks.action(task.pid, "missing", :cancel)
    assert {:error, :session_disconnected} = Tasks.steer(task.pid, "missing", "more")
    assert {:error, :session_disconnected} = Tasks.add(task.pid, "github", %{}, false)
  end

  @tag :custom_session
  test "an unfinished plan yields after automatic tracking and continuation runs once by default",
       ctx do
    provider =
      Scripted.new([
        Scripted.tool_call("plan", "todo", %{
          "action" => "set",
          "tasks" => [%{"title" => "Wait for build", "status" => "in_progress"}]
        }),
        Scripted.tool_call("build", "bash", %{
          "command" => "while [ ! -f finish ]; do sleep 0.1; done; printf DONE",
          "background" => true
        }),
        Scripted.complete("Waiting."),
        Scripted.complete("Build finished.")
      ])

    session =
      TaskFixtures.start_session(ctx, provider,
        state_dir: nil,
        watch_options: [poll_ms: 60_000, tick_ms: 60_000]
      )

    id = SessionFixtures.begin_turn(session, "Run the build in the background.")

    SessionFixtures.assert_finished(id, :stop, provider, requests: 3)
    {:ok, %{rows: [row]}} = Tasks.snapshot(session)
    assert row.watching?
    assert row.follow_up?
    File.write!(Path.join(ctx.dir, "finish"), "done")
    SessionFixtures.assert_finished(id, :stop, provider, requests: 4)
    assert {:error, :already_delivered} = Tasks.action(session, row.id, :follow_up)
  end

  test "chatty command previews keep the latest output on a UTF-8 boundary", ctx do
    # The 32 KB tail starts partway through a three-byte character.
    output = "OLD_HEAD" <> String.duplicate("測試", 10_000) <> "LATEST_TAIL!"

    {:ok, task_id} =
      Lemieux.Background.start(
        supervisor: ctx.runtime,
        session_id: ctx.id,
        owner: ctx.session,
        command: "fixture",
        cwd: ctx.dir,
        environment: Lemieux.Environment.local(),
        runner: fn _command, _opts -> {:ok, output, 0} end
      )

    assert {:ok, %{status: :exited}} =
             Lemieux.Background.await(ctx.runtime, ctx.id, task_id, 5000)

    assert {:ok, %{detail: detail, rows: [row]}} = Tasks.snapshot(ctx.session, "task:" <> task_id)
    assert row.status == "success"
    assert String.ends_with?(detail.logs, "LATEST_TAIL!")
    refute detail.logs =~ "OLD_HEAD"
    assert String.valid?(detail.logs)
    assert byte_size(detail.logs) < 32_100
    assert Scripted.requests(ctx.provider) == []
  end

  for inspection <- [:register, :show, :list, :bash] do
    @tag inspection: inspection, custom_session: true
    test "collected #{inspection} results do not produce a second completion answer", ctx do
      owner = self()

      provider =
        Scripted.new([
          Scripted.tool_call("start", "bash", %{
            "command" => "printf COLLECTED",
            "background" => true
          }),
          fn _request ->
            send(owner, {:ready_to_collect, self()})

            receive do
              {:collect, watch, task} ->
                case ctx.inspection do
                  :register ->
                    Scripted.tool_call("collect", "watch", %{
                      "action" => "register",
                      "source" => "background",
                      "target" => %{"task_id" => task.name}
                    })

                  :show ->
                    Scripted.tool_call("collect", "watch", %{
                      "action" => "show",
                      "id" => watch["id"]
                    })

                  :list ->
                    Scripted.tool_call("collect", "watch", %{"action" => "list"})

                  :bash ->
                    Scripted.tool_call("collect", "bash", %{"task_id" => task.name})
                end
            after
              60_000 -> raise "collection fixture was not released"
            end
          end,
          Scripted.complete("The collected command completed successfully.")
        ])

      session =
        TaskFixtures.start_session(ctx, provider,
          state_dir: Path.join(ctx.dir, "personal"),
          store: JSONL.new(Path.join(ctx.dir, "collected-sessions"))
        )

      id = SessionFixtures.begin_turn(session, "Start and collect the command.")

      assert_receive {:ready_to_collect, blocked}
      [task] = Lemieux.Background.list(ctx.runtime, id)
      assert {:ok, %{status: :exited}} = Lemieux.Background.await(ctx.runtime, id, task.id, 5000)
      {:ok, manager} = Lemieux.CLI.Watches.resolve(%{supervisor: ctx.runtime, session_id: id})

      Sync.state(manager, fn state ->
        match?([%{value: %{"status" => "completed"}}], Map.values(state.records))
      end)

      [watch] = Watches.list(manager)
      watch_id = watch["id"]
      send(blocked, {:collect, watch, task})
      assert_receive {:lemieux, ^id, {:finished, :stop}}

      Sync.state(manager, fn state ->
        match?(%{^watch_id => %{value: %{"delivery" => "delivered"}}}, state.records)
      end)

      assert length(Scripted.requests(provider)) == 3

      assert {:ok, %{"delivery" => "delivered", "continuation" => "already_delivered"}} =
               Watches.get(manager, watch_id)

      refute Enum.any?(Session.snapshot(session).entries, fn entry ->
               entry.type == :extension_state and
                 entry.payload["namespace"] == "lemieux.notification"
             end)

      assert {:ok, %{rows: [%{status: "success"}], detail: %{logs: "COLLECTED"}}} =
               Tasks.snapshot(session)
    end
  end

  test "hermetic CLI starts are tracked automatically and human controls spend no requests",
       ctx do
    :ok = Session.prompt(ctx.session, "Start the fixture in the background.")
    assert_receive {:lemieux, _, {:finished, :stop}}
    assert {:ok, %{rows: [row]}} = Tasks.snapshot(ctx.session)
    assert row.running? and row.watching?
    assert {:error, :running} = Tasks.action(ctx.session, row.id, :clear)
    assert {:error, :not_an_agent} = Tasks.steer(ctx.session, row.id, "more")
    assert row.follow_up?
    assert row.label == "printf READY; sleep 60"
    assert row.name == Shorthand.of(row.task_id)
    {:ok, manager} = Lemieux.CLI.Watches.resolve(%{supervisor: ctx.runtime, session_id: ctx.id})

    assert {:ok, canonical} =
             Lemieux.Extensions.Watches.register(manager, "background", %{"task_id" => row.name})

    assert canonical["target"] == row.target
    assert length(Lemieux.Extensions.Watches.list(manager)) == 1
    assert length(Scripted.requests(ctx.provider)) == 2
    assert :ok = Tasks.action(ctx.session, row.id, :stop)
    assert {:ok, %{rows: [stopped]}} = Tasks.snapshot(ctx.session, row.id)
    assert stopped.running?
    refute stopped.watching?
    assert :ok = Tasks.action(ctx.session, row.id, :watch)
    assert :ok = Tasks.action(ctx.session, row.id, :follow_up)
    assert {:ok, %{rows: [following]}} = Tasks.snapshot(ctx.session, row.id)
    refute following.follow_up?
    {:ok, manager} = Lemieux.CLI.Watches.resolve(%{supervisor: ctx.runtime, session_id: ctx.id})

    assert {:ok, %{"follow_up" => false}} =
             Lemieux.Extensions.Watches.register(manager, "background", row.target)

    assert :ok = Tasks.action(ctx.session, row.id, :cancel)
    assert {:ok, %{rows: [cancelled]}} = Tasks.snapshot(ctx.session, row.id)
    assert cancelled.status == "cancelled"
    refute cancelled.watching?
    assert {:error, :already_finished} = Tasks.action(ctx.session, row.id, :watch)
    assert :ok = Tasks.action(ctx.session, row.id, :clear)
    assert {:ok, %{detail: %{logs: ""}}} = Tasks.snapshot(ctx.session, row.id)
    assert length(Scripted.requests(ctx.provider)) == 2

    assert {:error, :task_unavailable} =
             Tasks.action(ctx.session, "task:another-session", :cancel)
  end

  test "an agent registration reuses the automatic observation", ctx do
    :ok = Session.prompt(ctx.session, "Start.")
    assert_receive {:lemieux, _, {:finished, :stop}}
    {:ok, %{rows: [row]}} = Tasks.snapshot(ctx.session)
    {:ok, manager} = Lemieux.CLI.Watches.resolve(%{supervisor: ctx.runtime, session_id: ctx.id})
    assert {:ok, watch} = Watches.register(manager, "background", row.target)
    assert watch["id"] == row.watch_id
    assert length(Watches.list(manager)) == 1

    assert Enum.any?(Session.snapshot(ctx.session).entries, fn entry ->
             entry.type == :tool_result and
               get_in(entry.payload, ["structured_content", "background_watch", "id"]) ==
                 row.watch_id
           end)

    assert :ok = Tasks.action(ctx.session, row.id, :cancel)
  end

  @tag :custom_session
  test "disabling monitoring retains native process inspection and cancellation", ctx do
    config = Path.join(ctx.dir, "disabled-watches.json")
    File.write!(config, JSON.encode!(%{"watches" => false}))

    provider = TaskFixtures.command_provider("Working in the background.")

    session =
      TaskFixtures.start_session(%{ctx | options: TaskFixtures.options(config)}, provider,
        store: JSONL.new(Path.join(ctx.dir, "disabled-sessions"))
      )

    id = SessionFixtures.begin_turn(session, "Start.")

    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert {:ok, %{monitoring?: false, rows: [row]}} = Tasks.snapshot(session)
    assert row.running?
    refute row.watching?
    assert row.watch_id == nil
    assert :ok = Tasks.action(session, row.id, :cancel)
    assert :ok = Tasks.action(session, row.id, :clear)
    assert {:error, :monitoring_unavailable} = Tasks.action(session, row.id, :watch)
    assert {:error, :monitoring_unavailable} = Tasks.add(session, "github", %{}, false)
    assert length(Scripted.requests(provider)) == 2
  end

  test "volatile managers end with their session and do not appear as sessions", ctx do
    {:ok, manager} = Lemieux.CLI.Watches.resolve(%{supervisor: ctx.runtime, session_id: ctx.id})
    assert Lemieux.sessions(ctx.runtime) == [{ctx.id, ctx.session}]
    ref = Sync.monitor(manager)
    GenServer.stop(ctx.session)
    assert_receive {:DOWN, ^ref, :process, ^manager, :normal}

    assert {:error, :watches_unavailable} =
             Lemieux.CLI.Watches.resolve(%{supervisor: ctx.runtime, session_id: ctx.id})

    assert Lemieux.sessions(ctx.runtime) == []
  end
end
