defmodule Lemieux.TUI.VerificationTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.CLI.Tasks
  alias Lemieux.Extensions.Verify
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.TUI
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir

  defmodule Environment do
    @behaviour Lemieux.Environment
    def read_file(_owner, _cwd, _path), do: {:error, :enoent}
    def write_file(_owner, _cwd, _path, _contents), do: {:ok, :created}

    def run(owner, command, _opts) when command in ["held-check", "mix test"] do
      {:ok,
       Stream.resource(
         fn -> :start end,
         fn
           :start ->
             send(owner, {:check_started, self()})
             {[{:data, "checking\e[31m fixture\e[0m\n"}], :held}

           :held ->
             receive do
               {:output, output} -> {[{:data, output}], :held}
               {:finish, event} -> {[event], :done}
             after
               60_000 -> {[{:failed, :fixture_not_released}], :done}
             end

           :done ->
             {:halt, :done}
         end,
         fn _ -> :ok end
       )}
    end
  end

  setup %{tmp_dir: dir} do
    SessionFixtures.runtime(Path.join(dir, "sessions")) |> Map.put(:dir, dir)
  end

  defp start(ctx, command) do
    {:ok, harness} = Harness.assemble(Harness.new(), [{Verify, command: command}])

    script = [
      Scripted.tool_call("write", "write", %{"path" => "file", "content" => "edited"}),
      Scripted.complete("Answer already received."),
      Scripted.complete("Next answer."),
      Scripted.complete("Answered queued question.")
    ]

    SessionFixtures.start_session(ctx, script,
      cwd: ctx.dir,
      harness: harness,
      environment: {Environment, self()}
    )
  end

  defp held(ctx, command \\ "held-check") do
    {session, provider} = start(ctx, command)
    id = Session.id(session)
    assert {:ok, state} = TUI.mount(test_mode: {80, 24}, start: fn -> {:ok, session} end)
    assert :ok = Session.prompt(session, "edit")
    assert_receive {:check_started, pump}

    assert_receive {:lemieux, ^id,
                    {:entry,
                     %{
                       type: :extension_state,
                       payload: %{
                         "namespace" => "lemieux.verify",
                         "value" => %{"last" => %{"status" => "running"}}
                       }
                     }}} = event

    assert {:noreply, state} = TUI.handle_info(event, put_in(state.conversation.busy?, true))
    assert state.turn.phase.kind == :verification
    assert screen(state) =~ "Answer received · verifying #{command}"
    assert Session.info(session).status == :busy
    assert {:error, :busy} = Session.prompt(session, "too soon")

    answers =
      for %{type: :assistant, payload: payload} <- Session.snapshot(session).entries,
          do: payload["content"]

    assert [%{"text" => "Answer already received.", "type" => "text"}] in answers

    assert {:ok, %{rows: [%{kind: :verification, running?: true} = row]}} =
             Tasks.snapshot(session)

    [{work, _}] =
      Registry.lookup(
        Lemieux.Supervisor.background_registry(ctx.runtime),
        {:verification, id, row.work_id}
      )

    assert :ok = LemieuxTest.Sync.state(work, &(&1.logs =~ "checking"))
    assert {:ok, %{detail: detail}} = Tasks.snapshot(session, row.id)
    assert detail.logs =~ "checking fixture"
    refute detail.logs =~ "\e"
    assert {:ok, reattached} = TUI.mount(test_mode: {80, 24}, start: fn -> {:ok, session} end)
    assert reattached.turn.phase.kind == :verification
    refute_receive {:lemieux, ^id, {:finished, _}}, 20
    {session, provider, row, pump, state}
  end

  test "Mix prerequisite failures finish with a blocked status without asking for repair", ctx do
    {session, provider, row, pump, state} = held(ctx, "mix test")

    send(
      pump,
      {:output,
       """
       Unchecked dependencies for environment test:
       * fixture_dependency (Hex package)
         the dependency is not available
       ** (Mix) Can't continue due to errors on dependencies
       """}
    )

    send(pump, {:finish, {:exit_status, 1}})
    state = fold_to_finish(Session.id(session), state)
    assert length(Scripted.requests(provider)) == 2
    assert screen(state) =~ "Verification blocked · mix test"
    assert {:ok, %{detail: %{status: "blocked", logs: logs}}} = Tasks.snapshot(session, row.id)
    assert logs =~ "Unchecked dependencies"
  end

  test "post-answer verification is visible and targeted cancellation preserves the answer",
       ctx do
    {session, provider, row, pump, state} = held(ctx)
    id = Session.id(session)

    # One check can exit after the registry lookup. The running check
    # must remain visible and cancellable even if its sibling never replies.
    registry = Lemieux.Supervisor.background_registry(ctx.runtime)
    closing = LemieuxTest.Sync.exit_on_call(registry, {:verification, id, "closing"})
    work_id = row.work_id
    assert {:ok, %{rows: [%{work_id: ^work_id, running?: true}]}} = Tasks.snapshot(session)
    assert :snapshot = Task.await(closing)

    monitor = Process.monitor(pump)
    assert {:ok, _} = Verify.set_enabled(session, false)
    assert :ok = Tasks.action(session, row.id, :cancel)
    assert_receive {:DOWN, ^monitor, :process, ^pump, _}
    done = fold_to_finish(id, state)
    refute done.conversation.busy?
    assert screen(done) =~ "Verification cancelled · held-check"
    assert Session.info(session).status == :idle

    assert {:ok,
            %{last: %{"status" => "cancelled", "command" => "held-check", "output" => output}}} =
             Verify.status(session)

    assert output =~ "checking fixture"
    assert {:ok, %{enabled: false}} = Verify.status(session)
    assert length(Scripted.requests(provider)) == 2
    assert :ok = Session.prompt(session, "continue")
    SessionFixtures.assert_finished(id, :stop, provider, requests: 3)
  end

  test "turn cancellation stops verification and records its specific lifecycle", ctx do
    {session, _provider, _row, pump, _state} = held(ctx)
    SessionFixtures.cancel_and_await_down(session, pump)
    id = Session.id(session)

    assert_receive {:lemieux, ^id,
                    {:entry,
                     %{
                       type: :extension_state,
                       payload: %{
                         "namespace" => "lemieux.verify",
                         "value" => %{"last" => %{"status" => "cancelled"}}
                       }
                     }}}

    assert Session.info(session).status == :idle
  end

  test "long assertion output stays in Tasks and the repair prompt stays in context", ctx do
    {session, provider, row, pump, state} = held(ctx)
    id = Session.id(session)
    diagnostics = Enum.map_join(1..120, "\n", &"assertion failure #{&1}")
    send(pump, {:output, diagnostics})
    send(pump, {:finish, {:exit_status, 1}})

    state = fold_to_finish(id, state)
    assert [_, _, repair] = Scripted.requests(provider)

    for entries <- [repair.entries, Session.snapshot(session).entries] do
      assert Enum.any?(entries, fn entry ->
               entry.type == :user && entry.payload["stop_hook"] &&
                 entry.payload["text"] =~ "assertion failure 120"
             end)
    end

    [{work, _}] =
      Registry.lookup(
        Lemieux.Supervisor.background_registry(ctx.runtime),
        {:verification, id, row.work_id}
      )

    # A fast check can finish before its caller reaches :await. A late
    # reader gets the original result, including the complete diagnostic.
    work_id = row.work_id

    assert %{"task_id" => ^work_id, "status" => "failed", "exit_status" => 1, "output" => log} =
             GenServer.call(work, :await)

    assert log =~ diagnostics
    monitor = Process.monitor(work)
    send(work, :expire)
    assert_receive {:DOWN, ^monitor, :process, ^work, :normal}
    assert {:ok, %{detail: detail}} = Tasks.snapshot(session, row.id)
    assert detail.status == "failed"
    assert detail.logs =~ "assertion failure 1\n"
    assert detail.logs =~ "assertion failure 120"

    assert {:ok, reopened} = TUI.mount(test_mode: {80, 24}, start: fn -> {:ok, session} end)

    for ui <- [state, reopened] do
      assert Enum.count(ui.lines, &match?({:verification, _, _}, &1)) == 2
      assert length(ui.lines) < 25
      text = screen(ui)
      assert text =~ "Verification failed (exit 1)"
      assert text =~ "F6 Tasks"
      refute text =~ "✓ Verification"
      refute text =~ "assertion failure"
      refute text =~ "Fix what your changes broke"
    end

    assert screen(reopened) =~ ~r/Answer already received.*Verification failed.*Next answer/s
    refute state.conversation.busy?
  end

  test "missing verification is shown once across edits, skipped turns and replay", ctx do
    {:ok, harness} = Harness.assemble(Harness.new(), [Verify])
    write = fn path -> Scripted.tool_call(path, "write", %{"path" => path, "content" => path}) end

    script = [
      write.("one.txt"),
      Scripted.complete("One."),
      write.("two.txt"),
      Scripted.complete("Two."),
      Scripted.complete("Text only.")
    ]

    {session, _provider} =
      SessionFixtures.start_session(ctx, script, cwd: ctx.dir, harness: harness)

    mount = fn ->
      {:ok, state} =
        TUI.mount(
          test_mode: {80, 24},
          start: fn -> {:ok, session} end,
          commands: [Lemieux.Conversation.Command.Verify]
        )

      state
    end

    id = Session.id(session)

    Enum.reduce(["edit one", "edit two", "answer"], mount.(), fn prompt, state ->
      assert :ok = Session.prompt(session, prompt)
      live = fold_to_finish(id, state)

      for view <- [live, mount.()] do
        assert [
                 {:verification, _,
                  "Verification unavailable · no verification command configured or discovered"}
               ] =
                 Enum.filter(view.lines, &match?({:verification, _, _}, &1))
      end

      live
    end)

    command(mount.(), "/verify status")
    assert_receive {:said, status}
    assert status =~ "no verification command configured or discovered"
  end

  test "unavailability is reported again after a different verification outcome" do
    receipt = fn seq, last ->
      Lemieux.Entry.new(:extension_state, %{
        "namespace" => "lemieux.verify",
        "value" => %{"last" => Map.put(last, "through_seq", seq)}
      })
    end

    missing = %{
      "status" => "unavailable",
      "reason" => "no verification command configured or discovered"
    }

    failed = %{"status" => "failed", "command" => "make test", "exit_status" => 1}

    entries = [
      receipt.(2, missing),
      receipt.(5, failed),
      receipt.(9, failed),
      receipt.(11, missing),
      receipt.(15, missing)
    ]

    view = %{width: 80, theme: TUI.Theme.dark(), renderers: %{}}
    saved = TUI.TranscriptPresentation.lines(entries, view)
    live = Enum.reduce(entries, tui(), fn entry, state -> info(state, {:entry, entry}) end)

    for lines <- [saved, Enum.reverse(live.lines)] do
      assert [unavailable, failure, failure, unavailable] =
               for({:verification, _, text} <- lines, do: text)

      assert unavailable =~ "Verification unavailable"
      assert failure =~ "Verification failed (exit 1)"
    end
  end

  defp fold_to_finish(id, state) do
    assert_receive {:lemieux, ^id, event}
    assert {:noreply, state} = TUI.handle_info({:lemieux, id, event}, state)
    if match?({:finished, :stop}, event), do: state, else: fold_to_finish(id, state)
  end

  test "an authorized later result is labeled as a new follow-up in live and saved views" do
    value = %{"follow_up" => true, "text" => "result arrived", "display_text" => "Result ready"}

    entry =
      Lemieux.Entry.new(:extension_state, %{
        "namespace" => "lemieux.notification",
        "value" => value
      })

    state = tui(lines: [{:model, "Earlier answer"}])
    assert {:noreply, state} = TUI.handle_info({:lemieux, state.id, {:entry, entry}}, state)
    assert screen(state) =~ "Follow-up · new results"

    rows =
      TUI.TranscriptPresentation.lines([entry], %{
        width: 80,
        theme: TUI.Theme.dark(),
        renderers: %{}
      })

    assert [{:lmx, "Follow-up · new results"}, {:lmx, "Result ready"}] = rows
  end

  for {event, status} <- [
        {{:exit_status, 0}, "passed"},
        {{:exit_status, 1}, "failed"},
        {{:timeout, 300_000}, "timed_out"}
      ] do
    test "#{status} verification settles with the original task status", ctx do
      {session, provider, row, pump, state} = held(ctx)
      id = Session.id(session)

      if unquote(status) == "passed",
        do: assert(:ok = Session.follow_up(session, "queued question"))

      send(pump, {:finish, unquote(Macro.escape(event))})
      state = fold_to_finish(id, state)
      assert screen(state) =~ "Verification " <> String.replace(unquote(status), "_", " ")

      # The queued question can finish while we render the edit. Its check
      # becomes the latest result, but the original task keeps its own status.
      assert {:ok, %{detail: %{id: task_id, status: unquote(status)}}} =
               Tasks.snapshot(session, row.id)

      assert task_id == row.id

      if unquote(status) == "passed" do
        assert_receive {:lemieux, ^id, {:finished, :stop}}

        assert {:ok,
                %{last: %{"status" => "skipped", "reason" => "no observed workspace changes"}}} =
                 Verify.status(session)
      else
        assert {:ok, %{last: %{"status" => unquote(status)}}} = Verify.status(session)
      end

      assert length(Scripted.requests(provider)) == 3
      assert Session.info(session).status == :idle
    end
  end

  for event <- [{:exit_status, 1}, {:timeout, 300_000}] do
    test "a repair after #{inspect(event)} preserves a queued follow-up", ctx do
      {session, provider, _row, pump, state} = held(ctx)
      id = Session.id(session)
      assert :ok = Session.follow_up(session, "queued question")
      send(pump, {:finish, unquote(Macro.escape(event))})
      fold_to_finish(id, state)
      assert_receive {:lemieux, ^id, {:finished, :stop}}
      assert [_, _, repair, queued] = Scripted.requests(provider)
      assert Enum.any?(repair.entries, &(&1.type == :user && &1.payload["stop_hook"]))
      assert %{"text" => "queued question"} = List.last(queued.entries).payload
      assert Session.info(session).status == :idle
    end
  end
end
