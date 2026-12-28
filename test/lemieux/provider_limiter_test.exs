defmodule Lemieux.ProviderLimiterTest do
  use ExUnit.Case, async: true

  alias Lemieux.Clock
  alias Lemieux.Clock.Manual
  alias Lemieux.ProviderLimiter
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias LemieuxTest.Sync

  test "bounds concurrency without blocking the caller's session process" do
    limiter = start_supervised!({ProviderLimiter, max_concurrency: 1})
    {:ok, first} = ProviderLimiter.checkout(limiter, :provider, "root-1", 10)
    task = Task.async(ProviderLimiter, :checkout, [limiter, :provider, "root-2", 10])
    Sync.state(limiter, &(queued(&1, :provider) == 1))
    assert Task.yield(task, 0) == nil

    assert %{active: 1, queued: 1, available_tokens: :infinity} =
             ProviderLimiter.snapshot(limiter).buckets.provider

    :ok = ProviderLimiter.release(first)
    assert {:ok, second} = Task.await(task)
    :ok = ProviderLimiter.release(second)
  end

  test "round-robins queued roots within one rate domain" do
    limiter = start_supervised!({ProviderLimiter, max_concurrency: 1})
    {:ok, held} = ProviderLimiter.checkout(limiter, :provider, "a", 1)
    waiters = enqueue(limiter, [{"a", :first}, {"a", :second}, {"b", :other}])
    assert_round_robin(limiter, held, waiters)
  end

  test "reconciles pessimistic token reservations with actual usage" do
    # On a manual clock no refill happens between the calls, so the balance
    # is exactly what reconciliation leaves: 100 - 80 reserved + 60 returned.
    clock = Manual.new()

    limiter =
      start_supervised!(
        {ProviderLimiter, max_concurrency: 1, tokens_per_interval: 100, clock: clock}
      )

    {:ok, lease} = ProviderLimiter.checkout(limiter, :provider, "root", 80)
    ProviderLimiter.reconcile(lease, 20)
    ProviderLimiter.release(lease)

    assert ProviderLimiter.snapshot(limiter).buckets.provider.available_tokens == 80

    assert {:ok, second} = ProviderLimiter.checkout(limiter, :provider, "root", 80)
    ProviderLimiter.release(second)
  end

  test "a late reconciliation cannot reoccupy a released slot or amend the next reservation" do
    clock = Manual.new()

    limiter =
      start_supervised!(
        {ProviderLimiter, max_concurrency: 1, tokens_per_interval: 100, clock: clock}
      )

    {:ok, first} = ProviderLimiter.checkout(limiter, :provider, "a", 10)
    ProviderLimiter.release(first)
    {:ok, second} = ProviderLimiter.checkout(limiter, :provider, "b", 15)
    ProviderLimiter.reconcile(first, 1)

    assert %{active: 1, available_tokens: balance} =
             ProviderLimiter.snapshot(limiter).buckets.provider

    assert balance == 75
    ProviderLimiter.release(second)

    assert %{active: 0, available_tokens: final} =
             ProviderLimiter.snapshot(limiter).buckets.provider

    assert final == 75
  end

  test "cancelling an unrelated root cannot rotate a blocked queue or strand its siblings" do
    limiter = start_supervised!({ProviderLimiter, max_concurrency: 1})
    {:ok, held} = ProviderLimiter.checkout(limiter, :provider, "held", 1)

    waiters =
      enqueue(limiter, [
        {"a", :first},
        {"a", :dropped},
        {"a", :second},
        {"b", :other},
        {"c", :cancel}
      ])

    Task.shutdown(waiters.dropped, :brutal_kill)
    Task.shutdown(waiters.cancel, :brutal_kill)
    Sync.state(limiter, &(queued(&1, :provider) == 3))
    assert_round_robin(limiter, held, waiters)
  end

  # Insert the second A ahead of B. Keep each owner alive until the grant is
  # observed so cleanup cannot advance the queue behind the test's back.
  defp enqueue(limiter, requests) do
    parent = self()

    for {{root, label}, count} <- Enum.with_index(requests, 1), into: %{} do
      task =
        Task.async(fn ->
          {:ok, lease} = ProviderLimiter.checkout(limiter, :provider, root, 1)
          send(parent, {:lease, label})

          receive do
            :release -> ProviderLimiter.release(lease)
          end
        end)

      Sync.state(limiter, &(queued(&1, :provider) == count))
      {label, task}
    end
  end

  defp assert_round_robin(limiter, held, waiters) do
    ProviderLimiter.release(held)

    for label <- [:first, :other, :second] do
      assert_receive {:lease, actual}
      assert actual == label
      task = Map.fetch!(waiters, label)
      send(task.pid, :release)
      assert Task.await(task) == :ok
    end

    assert ProviderLimiter.snapshot(limiter).buckets == %{}
    assert :sys.get_state(limiter).monitors == %{}
  end

  test "a dead owner releases its monitored lease" do
    limiter = start_supervised!({ProviderLimiter, max_concurrency: 1})
    parent = self()

    {owner, monitor} =
      spawn_monitor(fn ->
        {:ok, _lease} = ProviderLimiter.checkout(limiter, :provider, "root", 1)
        send(parent, :checked_out)
      end)

    assert_receive :checked_out
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}

    assert {:ok, lease} = ProviderLimiter.checkout(limiter, :provider, "other", 1)
    ProviderLimiter.release(lease)
  end

  test "rejects an estimate larger than a finite bucket instead of queueing forever" do
    limiter = start_supervised!({ProviderLimiter, tokens_per_interval: 100})

    assert {:error, {:request_exceeds_token_limit, 100}} =
             ProviderLimiter.checkout(limiter, :provider, "root", 101)

    refute Map.has_key?(ProviderLimiter.snapshot(limiter).buckets, :provider)
  end

  @tag :tmp_dir
  test "session provider tasks wait at the limiter and cancellation removes queued work",
       context do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime, provider_limiter: [max_concurrency: 1]})
    limiter = Lemieux.Supervisor.provider_limiter(runtime)
    {:ok, held} = ProviderLimiter.checkout(limiter, :shared_credential, "holder", 1)

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Scripted.new([Scripted.complete("late")]),
        provider_limit_key: :shared_credential,
        store: JSONL.new(context.tmp_dir),
        model: "test:model",
        tools: []
      )

    text = String.duplicate("x", 200_003)
    assert :ok = Session.prompt(session, text)
    Sync.state(limiter, fn state -> queued(state) == 1 end)
    assert Session.snapshot(session).status == :busy

    # The session owns this binary. A queued worker has no use for the
    # prepared request until it holds a lease, even on the custom-provider
    # path that is entitled to see the whole history.
    %{task: %{pid: worker}, turn_ref: ref} = :sys.get_state(session)
    assert holds_binary?(session, byte_size(text))
    refute holds_binary?(worker, byte_size(text))
    assert {:error, :cancelled} = GenServer.call(session, {:take_request, ref})

    assert :ok = Session.cancel(session)
    Sync.state(limiter, fn state -> queued(state) == 0 end)
    assert :sys.get_state(session).pending_dispatch == nil
    ProviderLimiter.release(held)

    assert {:ok, %{text: "late"}} = Session.await(session, "next")
    assert :sys.get_state(session).pending_dispatch == nil
  end

  defp holds_binary?(pid, bytes) do
    {:binary, binaries} = Process.info(pid, :binary)
    Enum.any?(binaries, fn {_address, size, _references} -> size == bytes end)
  end

  @tag :tmp_dir
  test "an admission refusal drops the prepared request without starting the provider", context do
    runtime = Module.concat(__MODULE__, "Rejected#{System.unique_integer([:positive])}")

    start_supervised!(
      {Lemieux.Supervisor, name: runtime, provider_limiter: [tokens_per_interval: 1]}
    )

    provider = Scripted.new([Scripted.complete("unexpected")])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: provider,
        store: JSONL.new(context.tmp_dir),
        model: "test:model"
      )

    assert {:ok,
            %{
              stop_reason: :error,
              error: {:provider_admission, {:request_exceeds_token_limit, 1}}
            }} =
             Session.await(session, "more than a single token")

    assert Scripted.requests(provider) == []
    assert %{pending_dispatch: nil, task: nil} = :sys.get_state(session)
  end

  @tag :tmp_dir
  test "a typed retry-after failure delays later requests in the same rate domain", context do
    clock = Manual.new()
    runtime = Module.concat(__MODULE__, "PenaltyRuntime#{System.unique_integer([:positive])}")

    start_supervised!(
      {Lemieux.Supervisor, name: runtime, provider_limiter: [max_concurrency: 1, clock: clock]}
    )

    limiter = Lemieux.Supervisor.provider_limiter(runtime)

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Scripted.new([Scripted.http_error(429, headers: %{"retry-after" => "1"})]),
        provider_limit_key: :shared_credential,
        store: JSONL.new(context.tmp_dir),
        model: "test:model",
        tools: [],
        subscriber: self(),
        # The penalty is the subject, not the retry: with retries on, the
        # session would honour the same header itself and send the request
        # again, which is a different test.
        provider_retry: false
      )

    assert :ok = Session.prompt(session, "rate limit me")
    assert_receive {:lemieux, _, {:finished, :error}}

    # The clock stands still, so the one-second penalty is in force for as
    # long as the assertions need — no window to outrun under load.
    Sync.state(limiter, fn state ->
      state.buckets.shared_credential.blocked_until == Clock.now_ms(clock) + 1_000
    end)

    waiter = Task.async(ProviderLimiter, :checkout, [limiter, :shared_credential, "other", 1])
    Sync.state(limiter, fn state -> queued(state) == 1 end)

    Manual.advance(clock, 999, settle: limiter)
    assert Task.yield(waiter, 0) == nil
    assert queued(:sys.get_state(limiter)) == 1

    Manual.advance(clock, 1, settle: limiter)
    assert {:ok, lease} = Task.await(waiter)
    ProviderLimiter.release(lease)
  end

  test "a penalty lifts on the real clock too" do
    # The one real-time check of the cooldown timer: a short penalty, and a
    # generous wait for the grant it releases. Only the eventual grant is
    # asserted, never how soon, so a slow machine cannot fail it.
    limiter = start_supervised!({ProviderLimiter, max_concurrency: 1})
    ProviderLimiter.penalize(limiter, :provider, 20)
    waiter = Task.async(ProviderLimiter, :checkout, [limiter, :provider, "root", 1])
    assert {:ok, lease} = Task.await(waiter)
    ProviderLimiter.release(lease)
  end

  test "a request short only of tokens is woken when the bucket has refilled" do
    # 100 tokens a second. The first request reserves and spends 80, so a
    # second asking for 50 waits for 30 more tokens: 300 ms. No lease is
    # active and no penalty is pending, so nothing but the refill itself can
    # wake it.
    clock = Manual.new()

    limiter =
      start_supervised!(
        {ProviderLimiter,
         max_concurrency: 1, tokens_per_interval: 100, interval_ms: 1_000, clock: clock}
      )

    {:ok, first} = ProviderLimiter.checkout(limiter, :provider, "root", 80)
    ProviderLimiter.release(first)
    waiter = Task.async(ProviderLimiter, :checkout, [limiter, :provider, "root", 50])
    Sync.state(limiter, &(queued(&1, :provider) == 1))

    Manual.advance(clock, 299, settle: limiter)
    assert Task.yield(waiter, 0) == nil
    assert ProviderLimiter.snapshot(limiter).buckets.provider.queued == 1

    Manual.advance(clock, 1, settle: limiter)
    assert {:ok, lease} = Task.await(waiter)
    ProviderLimiter.release(lease)
  end

  test "evicts idle buckets after release, token refill, and penalty expiry" do
    clock = Manual.new()
    unlimited = start_supervised!({ProviderLimiter, max_concurrency: 1, clock: clock}, id: :unlim)

    {:ok, lease} = ProviderLimiter.checkout(unlimited, {:tenant, 1}, "root", 10)
    assert Map.has_key?(ProviderLimiter.snapshot(unlimited).buckets, {:tenant, 1})
    ProviderLimiter.release(lease)
    assert ProviderLimiter.snapshot(unlimited).buckets == %{}

    # Duplicate release on an already evicted bucket must not recreate it.
    ProviderLimiter.release(lease)
    assert ProviderLimiter.snapshot(unlimited).buckets == %{}

    limited =
      start_supervised!(
        {ProviderLimiter,
         max_concurrency: 1, tokens_per_interval: 100, interval_ms: 1_000, clock: clock},
        id: :limited
      )

    {:ok, spent} = ProviderLimiter.checkout(limited, {:tenant, 2}, "root", 80)
    ProviderLimiter.release(spent)

    assert %{active: 0, available_tokens: tokens} =
             ProviderLimiter.snapshot(limited).buckets[{:tenant, 2}]

    assert tokens == 20

    Manual.advance(clock, 799, settle: limited)
    assert Map.has_key?(ProviderLimiter.snapshot(limited).buckets, {:tenant, 2})

    Manual.advance(clock, 1, settle: limited)
    assert ProviderLimiter.snapshot(limited).buckets == %{}

    # A shorter overlapping penalty does not shorten or duplicate the cooldown.
    ProviderLimiter.penalize(unlimited, {:tenant, 3}, 500)
    blocked_until = ProviderLimiter.snapshot(unlimited).buckets[{:tenant, 3}].blocked_until
    ProviderLimiter.penalize(unlimited, {:tenant, 3}, 200)

    assert ProviderLimiter.snapshot(unlimited).buckets[{:tenant, 3}].blocked_until ==
             blocked_until

    assert [] = Manual.advance(clock, 499, settle: unlimited)
    assert Map.has_key?(ProviderLimiter.snapshot(unlimited).buckets, {:tenant, 3})

    assert [_] = Manual.advance(clock, 1, settle: unlimited)
    assert ProviderLimiter.snapshot(unlimited).buckets == %{}
  end

  defp queued(state, key \\ :shared_credential) do
    state.buckets[key].queues
    |> Map.values()
    |> Enum.map(&:queue.len/1)
    |> Enum.sum()
  end
end
