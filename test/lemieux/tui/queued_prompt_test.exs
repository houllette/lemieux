defmodule Lemieux.TUI.QueuedPromptTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.TUI
  alias LemieuxTest.Sync

  @moduletag :tmp_dir

  setup do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    %{runtime: runtime}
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

    :ok =
      Sync.state(
        app,
        &(&1.user_state.history.queued == [] and not &1.user_state.conversation.busy?)
      )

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

    prepare = fn _ ->
      send(owner, {:preparing, self()})

      receive do
        :fail -> {:error, "reload refused"}
        :release -> :ok
      after
        :timer.minutes(1) -> exit(:fixture_was_not_released)
      end
    end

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

    :ok =
      Sync.state(
        app,
        &(&1.user_state.history.queued == [] and not &1.user_state.conversation.busy?)
      )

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

  defp through_finish(state) do
    id = state.id
    assert_receive {:lemieux, ^id, event}
    state = info(state, event)
    if match?({:finished, _}, event), do: state, else: through_finish(state)
  end

  test "preparation failures release the queue and do not dispatch the next item", ctx do
    provider = Scripted.new([])

    {app, _session} =
      screen_with_session(ctx, provider,
        before_prompt: fn _ -> raise "reload failed" end,
        prompt: "try again"
      )

    :ok = Sync.state(app, fn %{user_state: state} -> screen(state) =~ "could not send" end)
    assert state(app).history.queued == ["try again"]
    refute state(app).conversation.busy?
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
        store: JSONL.new(ctx.tmp_dir),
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

    :ok =
      Sync.state(
        app,
        &(&1.user_state.history.queued == [] and not &1.user_state.conversation.busy?)
      )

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
    hooks = [user_prompt: fn _text, _context -> {:deny, "blocked by hook"} end]
    provider = Scripted.new([])
    session = session(ctx, provider, hooks)
    note = "Output from `!ls`: README.md"

    state =
      tui(session: session, id: Session.id(session))
      |> sized()
      |> put_in([Access.key!(:conversation), Access.key!(:pending_context)], [note])

    failed = state |> type("explain the files") |> press("enter")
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
        store: JSONL.new(ctx.tmp_dir),
        hooks: hooks
      )

    session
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

  defp hold(owner, phase) do
    send(owner, {phase, self()})

    receive do
      :release -> :ok
    after
      :timer.minutes(1) -> exit(:fixture_was_not_released)
    end
  end
end
