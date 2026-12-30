defmodule Lemieux.Session.TimeLimitTest do
  use ExUnit.Case, async: true

  alias Lemieux.Clock.Manual
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tools.Read
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @now 1_900_000_000_000

  setup ctx do
    clock = start_supervised!({Manual, now: @now})
    Map.put(SessionFixtures.runtime(ctx), :clock, clock)
  end

  defp start(ctx, script, opts \\ []) do
    defaults = [clock: ctx.clock, time_limit_at_ms: @now + 90_000, subscriber: self()]
    SessionFixtures.start_session(ctx, script, Keyword.merge(defaults, opts))
  end

  test "active streaming and queued input do not renew a session's cutoff", ctx do
    turn = [{:text_delta, "working"}, {:delay, :timer.minutes(1)}, {:done, :stop}]
    {session, provider} = start(ctx, [turn, Scripted.complete("late")])
    Manual.advance(ctx.clock, 60_000)
    assert %{deadline_ms: 90_000, time_left_ms: 30_000} = Session.budget(session)

    id = SessionFixtures.begin_turn(session, "inspect")
    assert_receive {:lemieux, ^id, {:text_delta, _}}
    assert :ok = Session.follow_up(session, "more")
    Manual.advance(ctx.clock, 30_000, settle: session)
    assert_receive {:lemieux, ^id, {:finished, :deadline_exceeded}}
    assert %{status: :idle, queued_follow_ups: []} = Session.info(session)
    assert {:error, :deadline_exceeded} = Session.await(session, "again")
    assert {:error, :deadline_exceeded} = Session.retry(session)
    assert %{requests: 1, time_left_ms: 0} = Session.budget(session)
    assert [_] = Scripted.requests(provider)

    assert Enum.any?(
             Session.snapshot(session).entries,
             &match?(
               %{type: :cancelled, payload: %{"reason" => "deadline_exceeded"}},
               &1
             )
           )
  end

  test "expiry stops a blocked tool and never dispatches its continuation", ctx do
    observer = self()

    hold = fn _, _ ->
      send(observer, {:waiting, self()})
      Process.sleep(:timer.minutes(1))
      :allow
    end

    {session, provider} =
      start(
        ctx,
        [
          Scripted.tool_call("r", "read", %{"path" => "fixture"}),
          Scripted.complete("late")
        ],
        tools: [Read],
        hooks: [before_tool_call: hold]
      )

    id = SessionFixtures.begin_turn(session, "read")
    assert_receive {:waiting, worker}
    ref = Process.monitor(worker)
    Manual.advance(ctx.clock, 90_000)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}
    assert_receive {:lemieux, ^id, {:finished, :deadline_exceeded}}
    assert [_] = Scripted.requests(provider)
  end

  test "an already expired cutoff rejects work before recording a request", ctx do
    {session, provider} = start(ctx, [Scripted.complete("late")], time_limit_at_ms: @now)
    assert {:error, :deadline_exceeded} = Session.await(session, "too late")
    assert Scripted.requests(provider) == []
    assert %{requests: 0} = Session.budget(session)
  end

  test "notifications can still be recorded after expiry without starting inference", ctx do
    {session, provider} = start(ctx, [], time_limit_at_ms: @now)
    event = %{"id" => "slow-build", "text" => "Build finished"}

    assert {:error, :deadline_exceeded} =
             Session.deliver_notification(session, event, follow_up: true)

    assert :ok = Session.deliver_notification(session, event)
    assert :duplicate = Session.deliver_notification(session, event)
    assert [] = Scripted.requests(provider)
  end

  @tag :capture_log
  test "a retry queued before the timer cannot start after the cutoff", ctx do
    {session, provider} =
      start(ctx, [Scripted.http_error(503), Scripted.complete("late")],
        provider_retry: [base_delay_ms: 60_000]
      )

    id = SessionFixtures.begin_turn(session, "inspect")
    assert_receive {:lemieux, ^id, {:provider_retry, %{attempt: 1}}}

    # Both messages are waiting by the time the session can run again.
    :ok = :sys.suspend(session)

    try do
      Manual.advance(ctx.clock, 90_000)
    after
      :ok = :sys.resume(session)
    end

    assert_receive {:lemieux, ^id, {:finished, :deadline_exceeded}}
    assert %{requests: 1, time_left_ms: 0} = Session.budget(session)
    assert [_] = Scripted.requests(provider)
    refute Enum.any?(Manual.pending(ctx.clock), &(&1.destination == session))
  end

  test "a caller waiting for a prompt hook learns why the session stopped", ctx do
    observer = self()

    hold = fn _, _ ->
      send(observer, :checking_prompt)
      Process.sleep(:timer.minutes(1))
      :allow
    end

    {session, provider} = start(ctx, [Scripted.complete("late")], hooks: [user_prompt: hold])
    waiter = Task.async(fn -> Session.await(session, "inspect") end)
    assert_receive :checking_prompt
    Manual.advance(ctx.clock, 90_000)
    assert {:error, :deadline_exceeded} = Task.await(waiter)
    assert [] = Scripted.requests(provider)
  end

  test "a very long allowance can span multiple timers without renewal", ctx do
    chunk = 4_294_967_295
    {session, provider} = start(ctx, [], time_limit_at_ms: @now + chunk + 10)
    Manual.advance(ctx.clock, chunk, settle: session)
    send(session, {:time_limit, make_ref()})
    assert %{time_left_ms: 10} = Session.budget(session)
    Manual.advance(ctx.clock, 10)
    assert {:error, :deadline_exceeded} = Session.await(session, "late")
    assert [] = Scripted.requests(provider)
  end

  test "a softer reminder stays advisory and stopping early disarms the timer", ctx do
    {session, _} = start(ctx, [Scripted.complete("on time")], deadline_ms: 1_000)
    Manual.advance(ctx.clock, 2_000, settle: session)
    assert %{time_left_ms: 0} = Session.budget(session)
    assert {:ok, %{text: "on time"}} = Session.await(session, "test")
    assert Enum.any?(Manual.pending(ctx.clock), &(&1.destination == session))
    GenServer.stop(session)
    refute Enum.any?(Manual.pending(ctx.clock), &(&1.destination == session))
  end
end
