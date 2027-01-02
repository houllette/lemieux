defmodule Lemieux.TUI.QueuedPromptTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.TUI
  alias LemieuxTest.Sync

  @moduletag :tmp_dir

  setup {LemieuxTest.SessionFixtures, :runtime}

  test "queued slash panels take turns and leave the native draft and pasted text alone" do
    tiers = [{"flex", "Flexible delivery"}, {"fast", "Priority service"}]
    session = fake_session(snapshot("01SESSION"), priority_tiers: tiers)
    text = String.duplicate("界", 1_200)

    state =
      tui(session: session, priority_tiers: tiers, clock: fn -> 0 end)
      |> sized()
      |> type("az")
      |> press("left")
      |> TUI.Pastes.insert(text)

    state = put_in(state.history.queued, ["/priority", "/help model"])
    assert {:noreply, first} = TUI.handle_info(:continue_queued, state)
    assert first.modal.kind == :priority_picker
    assert first.history.queued == ["/help model"]
    assert {:noreply, ^first} = TUI.handle_info(:continue_queued, first)
    assert typed(first) == "a[1,200 Characters]z"

    closed = press(first, "esc")
    assert_receive :continue_queued
    assert {:noreply, second} = TUI.handle_info(:continue_queued, closed)
    assert second.modal.kind == :inspector
    assert second.history.queued == []
    assert second.terminal.pastes == state.terminal.pastes
    assert TUI.Pastes.text(second) == "a" <> text <> "z"
    assert second |> press("esc") |> press("backspace") |> typed() == "az"
  end

  test "a refused retry keeps the next queued command behind its answer", ctx do
    provider = Scripted.new([])
    session = session(ctx, provider, [])
    state = tui(session: session, id: Session.id(session)) |> sized() |> type("saved draft")
    queued = put_in(state.history.queued, ["/retry", "/name after"])

    assert {:noreply, waiting} = TUI.handle_info(:continue_queued, queued)
    assert waiting.history.queued == ["/name after"]
    assert waiting.history[:dispatch]
    assert {:noreply, ^waiting} = TUI.handle_info(:continue_queued, waiting)
    assert_receive {_, {:error, :nothing_to_retry}} = reply

    assert {:noreply, done} = TUI.handle_info(reply, waiting)
    assert done.history.queued == []
    assert done.history[:dispatch] == nil
    assert typed(done) == "saved draft"
    refute done.conversation.busy?
    refute {:you, "/retry"} in done.lines

    assert [
             {:command, %{label: "Name", value: "after"}},
             {:space, ""},
             {:command, %{label: "/retry", tone: :warning, value: reason}}
           ] = done.lines

    assert reason =~ "nothing failed"
    assert Scripted.requests(provider) == []
  end

  test "a retry starts only the failed request and an immediate answer leaves the screen idle",
       ctx do
    provider =
      Scripted.new([
        Scripted.error({:missing_api_key, :anthropic, "UNUSED"}),
        Scripted.complete("Recovered")
      ])

    {app, session} = screen_with_session(ctx, provider, [])
    id = Session.id(session)
    :ok = Session.subscribe(session, self())
    input(app, "Check the release notes", "enter")
    assert_receive {:lemieux, ^id, {:finished, :error}}
    :ok = Sync.state(app, &(not &1.user_state.conversation.busy?))
    input(app, "/retry", "enter")
    assert_receive {:lemieux, ^id, {:finished, :stop}}

    :ok =
      Sync.state(
        app,
        &(screen(&1.user_state) =~ "Recovered" and not &1.user_state.conversation.busy?)
      )

    done = state(app)
    assert done.history[:dispatch] == nil
    assert done.turn.started_at == nil
    refute {:you, "/retry"} in done.lines

    assert Enum.any?(
             done.lines,
             &match?({:command, %{label: "/retry", value: "Retrying the failed request"}}, &1)
           )

    assert [first, retried] = Scripted.requests(provider)
    assert latest_input(first) == latest_input(retried)
    assert Enum.count(retried.entries, &(&1.type == :user)) == 1
  end

  test "a retry answer that belongs to another session cannot start its spinner" do
    {pending, task} = held_retry()
    send(task.pid, :release)
    assert :ok = Task.await(task)
    assert_receive {_, :ok} = reply

    switched = %{pending | session: fake_session(snapshot("01OTHER"))}
    assert {:noreply, ignored} = TUI.handle_info(reply, switched)
    assert ignored.history[:dispatch] == nil
    assert ignored.lines == switched.lines
    refute ignored.conversation.busy?
    assert ignored.turn.started_at == nil
  end

  test "cancelling retry admission leaves a draft intact and drops a late answer" do
    {pending, task} = held_retry()
    cancelled = pending |> type("new draft") |> TUI.PromptDispatch.cancel()
    assert cancelled.history[:dispatch] == nil
    assert typed(cancelled) == "new draft"
    assert cancelled.lines == []
    send(task.pid, :release)
    assert :ok = Task.await(task)
    refute_receive {_, :ok}, 40
  end

  test "unavailable and disallowed retries never reach the session" do
    assert screen(command(tui(), "/retry")) =~ "No session is running"

    policy = fn
      :retry -> {:deny, "Retries are turned off"}
      _ -> :allow
    end

    denied = tui(session: self(), command_policy: policy) |> command("/retry")
    assert screen(denied) =~ "Retries are turned off"
    refute denied.history[:dispatch]
    refute_received {:"$gen_call", _, :retry}
  end

  test "a late notification wins during preparation and the queued prompts reach the provider in order",
       ctx do
    owner = self()
    prepare = fn _session -> hold(owner, :preparing) end

    held = fn _request ->
      hold(owner, :following)
      Scripted.complete("followed up")
    end

    provider =
      Scripted.new([
        Scripted.complete("done"),
        held,
        Scripted.complete("one"),
        Scripted.complete("two")
      ])

    {app, session} = screen_with_session(ctx, provider, before_prompt: prepare)

    input(app, "original", "enter")
    assert_receive {:preparing, initial}
    input(app, "first", "tab")
    input(app, "second", "tab")
    send(initial, :release)

    assert_receive {:preparing, pending}
    assert state(app).history.queued == ["first", "second"]
    refute "first" in state(app).history.entries
    refute {:you, "first"} in state(app).lines
    send(app, :continue_queued)
    inject(app, "1", ["alt"])
    inject(app, "u", ["alt"])
    assert state(app).history.queued == ["first", "second"]

    event = %{"id" => "late-result", "text" => "subagent finished"}
    assert :ok = Session.deliver_notification(session, event, follow_up: true)
    assert_receive {:following, follow_up}

    :ok =
      Sync.state(
        app,
        fn %{user_state: screen} ->
          screen.conversation.busy? and is_nil(screen.history[:dispatch])
        end,
        fn -> send(pending, :release) end
      )

    assert state(app).history.queued == ["first", "second"]
    refute {:you, "first"} in state(app).lines
    inject(app, "d")

    send(follow_up, :release)
    assert_receive {:preparing, retried}
    send(retried, :release)
    assert_receive {:preparing, final}
    assert state(app).history.queued == ["second"]
    send(final, :release)

    await_drained(app)

    finished = state(app)
    assert typed(finished) == "d"
    assert finished.history.entries == ["second", "first", "original"]
    assert Enum.count(finished.lines, &(&1 == {:you, "first"})) == 1

    assert Enum.map(Scripted.requests(provider), &latest_input/1) ==
             ["original", "subagent finished", "first", "second"]
  end

  test "a refused prompt stays first and available for editing without an optimistic echo", ctx do
    hooks = [user_prompt: fn _text, _context -> {:deny, "ask first"} end]
    provider = Scripted.new([])
    session = session(ctx, provider, hooks)
    screen = tui(session: session, id: Session.id(session)) |> sized()
    staged = put_in(screen.history.queued, ["check it", "later"])
    assert {:noreply, rejected} = TUI.handle_info(:continue_queued, staged)
    assert rejected.history.queued == ["check it", "later"]
    refute rejected.conversation.busy?
    refute {:you, "check it"} in rejected.lines
    assert screen(rejected) =~ "ask first"
    assert typed(press(rejected, "e", ["alt"])) == "check it"
    assert Scripted.requests(provider) == []
  end

  test "an explicit retry sends the original input once and preserves the untrimmed history",
       ctx do
    owner = self()

    prepare = fn _ -> hold(owner, :preparing) end

    provider = Scripted.new([Scripted.complete("answered")])

    {app, _session} =
      screen_with_session(ctx, provider, before_prompt: prepare, prompt: "  draft  ")

    assert_receive {:preparing, initial}
    send(initial, :fail)
    :ok = Sync.state(app, &(&1.user_state.history[:queue_failed?] == true))
    send(app, :continue_queued)
    assert state(app).history.queued == ["  draft  "]
    assert is_nil(state(app).history[:dispatch])
    inject(app, "enter")
    assert_receive {:preparing, retry}
    send(retry, :release)

    await_drained(app)

    assert state(app).history.entries == ["  draft  "]
    assert [request] = Scripted.requests(provider)
    assert latest_input(request) == "draft"
  end

  test "a busy synchronous dispatch keeps attached notes and the unsent draft", ctx do
    owner = self()

    provider =
      Scripted.new([
        fn _ ->
          hold(owner, :following)
          Scripted.complete("done")
        end,
        Scripted.complete("answered")
      ])

    session = session(ctx, provider, [])
    assert :ok = Session.subscribe(session, self())

    assert :ok =
             Session.deliver_notification(session, %{"id" => "late", "text" => "done"},
               follow_up: true
             )

    assert_receive {:following, follow_up}
    screen = tui(session: session, id: Session.id(session)) |> sized() |> type("unfinished")
    screen = put_in(screen.history.queued, ["first"])
    screen = put_in(screen.conversation.pending_context, ["test output"])
    assert {:noreply, waiting} = TUI.handle_info(:continue_queued, screen)
    assert waiting.history.queued == ["first"]
    assert waiting.conversation.pending_context == ["test output"]
    assert typed(waiting) == "unfinished"
    send(follow_up, :release)
    finished = through_finish(waiting) |> through_finish()
    assert finished.history.queued == []
    assert finished.conversation.pending_context == []
    assert typed(finished) == "unfinished"
    assert [_, request] = Scripted.requests(provider)
    assert latest_input(request) == "test output\n\nfirst"
  end

  test "preparation failures release the queue and do not dispatch the next item", ctx do
    owner = self()
    provider = Scripted.new([])

    {app, _session} =
      screen_with_session(ctx, provider,
        before_prompt: fn _ -> hold(owner, :preparing) end,
        prompt: "try again"
      )

    assert_receive {:preparing, task}
    input(app, "later", "tab")
    send(task, :raise)
    :ok = Sync.state(app, fn %{user_state: state} -> screen(state) =~ "could not send" end)
    assert state(app).history.queued == ["try again", "later"]
    refute_receive {:preparing, _}, 50
    refute state(app).conversation.busy?
    inject(app, "1", ["alt"])
    inject(app, "e", ["alt"])
    assert typed(state(app)) == "try again"
    assert Scripted.requests(provider) == []
  end

  test "cancelling while preparing stops the task and keeps the queued prompt", ctx do
    owner = self()
    provider = Scripted.new([])

    {app, _session} =
      screen_with_session(ctx, provider,
        before_prompt: fn _session -> hold(owner, :preparing) end,
        prompt: "hold this"
      )

    assert_receive {:preparing, task}
    monitor = Process.monitor(task)
    inject(app, "c", ["ctrl"])
    assert_receive {:DOWN, ^monitor, :process, ^task, _reason}
    assert state(app).history.queued == ["hold this"]
    refute state(app).conversation.busy?
    assert Scripted.requests(provider) == []
  end

  test "resuming a stopped session retains a prompt that was still being prepared", ctx do
    owner = self()
    provider = Scripted.new([Scripted.complete("answered")])

    resume = fn id, subscriber ->
      Lemieux.resume_session(
        supervisor: ctx.runtime,
        provider: provider,
        model: "test:model",
        store: ctx.store,
        resume: id,
        subscriber: subscriber
      )
    end

    {app, session} =
      screen_with_session(ctx, provider,
        before_prompt: fn _session -> hold(owner, :preparing) end,
        resume_session: resume,
        prompt: "recover me"
      )

    assert_receive {:preparing, task}
    monitor = Process.monitor(task)
    :ok = GenServer.stop(session)
    assert_receive {:DOWN, ^monitor, :process, ^task, _reason}
    :ok = Sync.state(app, &(not is_nil(&1.user_state.resume.down)))
    inject(app, "enter")
    :ok = Sync.state(app, &(&1.user_state.session != session and not &1.user_state.resume.busy?))
    assert state(app).history.queued == ["recover me"]
    assert state(app).history[:queue_failed?]
    assert Scripted.requests(provider) == []
    inject(app, "enter")
    assert_receive {:preparing, retry}
    send(retry, :release)

    await_drained(app)

    assert [request] = Scripted.requests(provider)
    assert latest_input(request) == "recover me"
  end

  test "a head being revised stays before later items when a turn ends", ctx do
    provider = Scripted.new([Scripted.complete("one"), Scripted.complete("two")])
    session = session(ctx, provider, [])
    :ok = Session.subscribe(session, self())
    state = tui(session: session, id: Session.id(session)) |> sized()
    state = put_in(state.conversation.busy?, true)
    state = put_in(state.history.queued, ["first", "second"])
    editing = state |> press("e", ["alt"]) |> info({:finished, :stop})
    assert editing.history.queued == ["second"]
    revised = editing |> type("!") |> press("enter")
    assert_receive :continue_queued
    assert {:noreply, first} = TUI.handle_info(:continue_queued, revised)
    final = through_finish(first) |> through_finish()
    assert final.history.queued == []
    assert Enum.map(Scripted.requests(provider), &latest_input/1) == ["first!", "second"]
  end

  test "non-queued prompt failure preserves consumed pending_context notes", ctx do
    owner = self()

    hooks = [
      user_prompt: fn text, _context ->
        send(owner, {:attempted, text})
        {:deny, "blocked by hook"}
      end
    ]

    provider = Scripted.new([])
    session = session(ctx, provider, hooks)
    note = "Output from `!ls`: README.md"

    state =
      tui(session: session, id: Session.id(session))
      |> sized()
      |> put_in([Access.key!(:conversation), Access.key!(:pending_context)], [note])

    failed = command(state, "explain the files")
    assert_receive {:attempted, text}
    assert text == note <> "\n\nexplain the files"
    assert failed.conversation.pending_context == [note]
    assert screen(failed) =~ "blocked by hook"
    assert Scripted.requests(provider) == []
  end

  defp screen_with_session(ctx, provider, opts) do
    session = session(ctx, provider, [])
    tasks = start_supervised!(Task.Supervisor)

    start = fn ->
      :ok = Session.subscribe(session, self())
      {:ok, session}
    end

    app =
      start_supervised!(
        {TUI, [test_mode: {80, 24}, name: nil, start: start, task_supervisor: tasks] ++ opts}
      )

    {app, session}
  end

  defp session(ctx, provider, hooks) do
    {:ok, session} =
      Lemieux.start_session(
        supervisor: ctx.runtime,
        provider: provider,
        model: "test:model",
        store: ctx.store,
        hooks: hooks
      )

    session
  end

  defp await_drained(app) do
    :ok =
      Sync.state(
        app,
        &(&1.user_state.history.queued == [] and not &1.user_state.conversation.busy?)
      )
  end

  defp state(app), do: :sys.get_state(app).user_state

  defp latest_input(request) do
    request.entries
    |> Enum.filter(&(&1.type == :user))
    |> List.last()
    |> Map.fetch!(:payload)
    |> Map.fetch!("text")
  end

  defp input(app, text, final) do
    Enum.each(String.graphemes(text) ++ [final], &inject(app, &1))
  end

  defp inject(app, code, modifiers \\ []),
    do: ExRatatui.Runtime.inject_event(app, key(code, modifiers))

  defp held_retry do
    owner = self()

    task =
      Task.async(fn ->
        receive do
          {:"$gen_call", from, :retry} ->
            hold(owner, :retry_received)
            GenServer.reply(from, :ok)
        end
      end)

    pid = task.pid
    pending = tui(session: pid) |> command("/retry")
    assert_receive {:retry_received, ^pid}
    {pending, task}
  end

  defp hold(owner, phase) do
    send(owner, {phase, self()})

    receive do
      :fail when phase == :preparing -> {:error, "reload refused"}
      :raise when phase == :preparing -> raise "reload failed"
      :release -> :ok
    after
      :timer.minutes(1) -> exit(:fixture_was_not_released)
    end
  end
end
