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
    def read_file(_owner, _cwd, "baseline" <> _), do: {:ok, "baseline evidence"}
    def read_file(_owner, _cwd, _path), do: {:error, :enoent}
    def write_file(_owner, _cwd, _path, _contents), do: {:ok, :created}

    def run(_owner, "probe", _opts),
      do: {:ok, [{:data, "build failed before the patch\n"}, {:exit_status, 1}]}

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
    assert screen(state) =~ "Answer pending · verifying #{command}"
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
      assert Enum.count(ui.lines, &match?({:verification, _, _}, &1)) == 1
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

    status = mount.() |> command("/verify status") |> report_reply()
    assert screen(status) =~ "no verification command configured or discovered"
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
    assert screen(state) =~ "answer pending"
    refute screen(info(state, {:finished, :stop})) =~ "answer pending"

    rows =
      TUI.TranscriptPresentation.lines([entry], %{
        width: 80,
        theme: TUI.Theme.dark(),
        renderers: %{}
      })

    assert [{:handoff, _, "Follow-up · new results"}, {:lmx, "Result ready"}] = rows
  end

  defp mount(session) do
    assert {:ok, state} = TUI.mount(test_mode: {80, 24}, start: fn -> {:ok, session} end)
    state
  end

  test "a denied notification follow-up has no pending answer or model request", ctx do
    hooks = [user_prompt: fn _, _ -> {:deny, "wait for a person"} end]
    {session, provider} = SessionFixtures.start_session(ctx, [], hooks: hooks)
    id = Session.id(session)
    state = mount(session)
    event = %{"id" => "late", "text" => "Build failed"}
    assert :ok = Session.deliver_notification(session, event, follow_up: true)
    assert_receive {:lemieux, ^id, {:entry, %{type: :extension_state}} = notice}
    assert_receive {:lemieux, ^id, {:entry, %{type: :error}} = error}
    live = state |> info(notice) |> info(error)

    for view <- [live, mount(reopen(ctx, session))] do
      assert screen(view) =~ "Build failed"
      assert screen(view) =~ "wait for a person"
      refute screen(view) =~ "answer pending"
      refute view.conversation.busy?
    end

    assert Scripted.requests(provider) == []
  end

  test "replay distinguishes a live check from a check with no final receipt" do
    pending = %{"task_id" => "one", "status" => "running", "command" => "mix test"}

    receipt =
      Lemieux.Entry.new(:extension_state, %{
        "namespace" => "lemieux.verify",
        "value" => %{"last" => pending}
      })

    view = %{width: 80, theme: TUI.Theme.dark(), renderers: %{}}

    replay = fn busy? ->
      rows = TUI.TranscriptPresentation.lines([receipt], Map.put(view, :busy?, busy?))
      screen(tui(lines: Enum.reverse(rows)))
    end

    assert replay.(true) =~ "Answer pending · verifying mix test"
    refute replay.(false) =~ "Answer pending"
    assert replay.(false) =~ "Verification incomplete · mix test"
  end

  test "a person can paste a verification message without losing the prompt on replay", ctx do
    {:ok, harness} = Harness.assemble(Harness.new(), [{Verify, command: "held-check"}])

    {session, _} =
      SessionFixtures.start_session(ctx, [Scripted.complete("Explained.")], harness: harness)

    text = "[lmx verify] After your changes, `mix test` failed.\nExplain this failure."
    assert :stop = SessionFixtures.prompt_and_wait(session, text)
    [%{id: prompt_id}] = Enum.filter(Session.snapshot(session).entries, &(&1.type == :user))
    restored = mount(reopen(ctx, session))
    assert screen(restored) =~ "[lmx verify] After your changes"
    assert screen(restored) =~ "Explain this failure."
    assert restored.history.entries == [text]

    assert {:ok, %{last: %{"status" => "skipped", "prompt_id" => ^prompt_id}}} =
             Verify.status(restored.session)
  end

  test "only an old failed check identifies its unmarked repair message" do
    last = %{"command" => "mix test", "status" => "failed"}

    text =
      "[lmx verify] After your changes, `mix test` (the configured check) failed with exit status 1."

    entry = Lemieux.Entry.new(:user, %{"text" => text})

    replay = fn check ->
      receipt =
        Lemieux.Entry.new(:extension_state, %{
          "namespace" => "lemieux.verify",
          "value" => %{"last" => check}
        })

      TUI.TranscriptPresentation.lines([receipt, entry], %{
        width: 80,
        theme: TUI.Theme.dark(),
        renderers: %{}
      })
    end

    refute {:you, text} in replay.(last)
    assert {:you, text} in replay.(Map.put(last, "through_seq", 9))
    assert {:you, text} in replay.(%{last | "command" => "another check"})
  end

  test "a local command during a review does not strand its pending heading" do
    entry = Lemieux.Entry.new(:user, %{"text" => "[lmx verify] timeout", "stop_hook" => true})

    state =
      tui(lines: [{:model, "Main answer"}])
      |> info({:entry, entry})
      |> TUI.Transcript.say(:you, "/status")
      |> TUI.Transcript.say(:model, "The test passes independently.")
      |> TUI.Handoff.settle("unchanged")

    assert screen(state) =~ ~r/Main answer.*Findings · no further edits.*\/status.*test passes/s
    refute screen(state) =~ "answer pending"
  end

  defp reopen(ctx, session) do
    id = SessionFixtures.stop(ctx, session)
    {resumed, provider} = SessionFixtures.resume(ctx, id)
    assert Session.id(resumed) == id
    assert Scripted.requests(provider) == []
    resumed
  end

  defp review(ctx, follow_up) do
    {:ok, harness} = Harness.assemble(Harness.new(), [{Verify, command: "held-check"}])

    script = [
      Scripted.tool_call("original", "write", %{"path" => "file", "content" => "edited"}),
      Scripted.complete("Main handoff with PR link.")
      | follow_up
    ]

    {session, provider} =
      SessionFixtures.start_session(ctx, script,
        cwd: ctx.dir,
        harness: harness,
        environment: {Environment, self()}
      )

    state = mount(session)
    assert :ok = Session.prompt(session, "edit")
    assert_receive {:check_started, pump}
    send(pump, {:output, "original failure evidence\n"})
    {session, provider, pump, put_in(state.conversation.busy?, true)}
  end

  test "a timed-out check keeps the main answer and separates findings without another edit",
       ctx do
    reads =
      for n <- 1..6, do: Scripted.tool_call("read-#{n}", "read", %{"path" => "baseline-#{n}"})

    finding = Scripted.complete("The baseline fails too.")
    {session, provider, pump, state} = review(ctx, reads ++ [finding])
    send(pump, {:finish, {:timeout, 300_000}})
    live = fold_to_finish(Session.id(session), state)

    session = reopen(ctx, session)

    for view <- [live, mount(session)] do
      text = screen(view)

      assert text =~
               ~r/Main handoff.*Verification timed out.*Findings · no further edits.*The baseline fails too/s

      assert text =~ "6 tools"
      assert screen(press(view, "o", ["ctrl"])) =~ "baseline evidence"
      assert text =~ "F6 Tasks"
      refute text =~ "Answer pending"
      refute Enum.any?(view.history.entries, &String.starts_with?(&1, "[lmx verify]"))
      refute text =~ "baseline evidence"
      refute Enum.any?(view.lines, &match?({:tool_detail, "read-" <> _, _, _}, &1))
    end

    assert {:ok, %{rows: [%{status: "timed_out", logs: logs}]}} = Tasks.snapshot(session)
    assert logs =~ "original failure evidence"
    assert length(Scripted.requests(provider)) == 9

    assert Enum.any?(
             Session.snapshot(session).entries,
             &((&1.payload["output"] || "") =~ "baseline evidence")
           )

    assert {:ok, %{last: %{"status" => "timed_out", "review" => %{"outcome" => "unchanged"}}}} =
             Verify.status(session)
  end

  test "a real repair supersedes the first answer and retains both verification logs", ctx do
    repair = Scripted.tool_call("fix", "write", %{"path" => "file", "content" => "fixed"})

    {session, provider, pump, state} =
      review(ctx, [repair, Scripted.complete("Fixed the regression.")])

    send(pump, {:finish, {:exit_status, 1}})
    assert_receive {:check_started, second}
    send(second, {:output, "repair evidence\n"})
    send(second, {:finish, {:exit_status, 0}})
    live = fold_to_finish(Session.id(session), state)

    session = reopen(ctx, session)

    for view <- [live, mount(session)] do
      text = screen(view)

      assert text =~
               ~r/Main handoff.*Verification failed.*Revised answer · workspace changed.*Fixed the regression.*Verification passed/s

      refute text =~ "Answer pending"
      refute text =~ "no further edits"
    end

    assert {:ok, %{rows: rows}} = Tasks.snapshot(session)
    assert Enum.any?(rows, &(&1.status == "failed" and &1.logs =~ "original failure evidence"))
    assert Enum.any?(rows, &(&1.status == "passed" and &1.logs =~ "repair evidence"))
    assert length(Scripted.requests(provider)) == 4
  end

  test "unobserved shell effects and a failing probe stay visible after the review", ctx do
    probe = Scripted.tool_call("probe", "bash", %{"command" => "probe"})
    {session, _, pump, state} = review(ctx, [probe, Scripted.complete("Investigation complete.")])
    send(pump, {:finish, {:exit_status, 1}})
    live = fold_to_finish(Session.id(session), state)

    for view <- [live, mount(reopen(ctx, session))] do
      text = screen(view)
      assert text =~ "workspace changes unconfirmed"
      assert text =~ "build failed before the patch"
      refute text =~ "no further edits"
    end
  end

  for follow_up? <- [false, true] do
    test "an idle background result with follow_up: #{follow_up?} stays attached to its task",
         ctx do
      script = [
        Scripted.complete("Main handoff."),
        Scripted.tool_call("look", "read", %{"path" => "baseline"}),
        Scripted.complete("New finding about the build.")
      ]

      {session, provider} =
        SessionFixtures.start_session(ctx, script, environment: {Environment, self()})

      id = Session.id(session)
      state = mount(session)
      assert :ok = Session.prompt(session, "do the work")
      idle = fold_to_finish(id, state)
      assert Session.info(session).status == :idle

      event = %{
        "id" => "background-build",
        "text" => "full log evidence",
        "background_results" => [
          %{"name" => "wayne-gretzky", "status" => "Failed", "summary" => "Build assets"}
        ]
      }

      assert :ok = Session.deliver_notification(session, event, follow_up: unquote(follow_up?))
      assert_receive {:lemieux, ^id, {:entry, %{type: :extension_state}} = event_received}
      live = info(idle, event_received)
      live = if unquote(follow_up?), do: fold_to_finish(id, live), else: live

      session = reopen(ctx, session)

      for view <- [live, mount(session)] do
        text = screen(view)
        assert text =~ ~r/Main handoff.*Task update.*wayne-gretzky.*Failed.*Build assets/s
        refute text =~ "full log evidence"
        refute "full log evidence" in view.history.entries
        refute text =~ "baseline evidence"
        refute view.conversation.busy?

        if unquote(follow_up?) do
          assert text =~ "Follow-up · new results"
          refute text =~ "answer pending"
          assert text =~ "New finding about the build"
        else
          refute text =~ "Follow-up"
          refute text =~ "New finding"
          assert is_nil(view.turn.started_at)
        end
      end

      assert length(Scripted.requests(provider)) == if(unquote(follow_up?), do: 3, else: 1)
      assert :duplicate = Session.deliver_notification(session, event, follow_up: true)
      assert Session.info(session).status == :idle
    end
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
