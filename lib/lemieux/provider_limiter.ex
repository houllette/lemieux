defmodule Lemieux.ProviderLimiter do
  @moduledoc """
  Admission for provider requests that share a credential or rate domain.

  Sessions call this boundary from their already-supervised provider tasks, so
  waiting for admission never blocks the session process. Leases are monitored:
  a cancelled or crashed provider task releases its concurrency slot without a
  cleanup message. Queueing is round-robin by root session inside each key so a
  busy root cannot permanently stand in front of another tenant's work.

  Lemieux cannot infer credential tenancy from a provider tuple. A host may pass
  a shared limiter process and an explicit key to every relevant session. The
  mount-local limiter is the safe default for CLI and single-tenant runtimes;
  its default token rate is unlimited until the host supplies measured limits.

  This module intentionally owns admission, not retries. `penalize/3` honors a
  provider's retry-after observation for later requests, while the request that
  saw the limit remains an ordinary failed provider call in its transcript.

  It is the shipped `Lemieux.Provider.Admission`: the four functions the loop
  calls are that behaviour's callbacks, with the limiter's own `GenServer`
  name as the ref. A host that wants a different algorithm implements the
  behaviour and names its module in `Lemieux.Supervisor`'s `:provider_limiter`
  option; `snapshot/1` and the token bucket are this implementation's, not
  the contract's.
  """

  use GenServer

  alias Lemieux.Clock

  @behaviour Lemieux.Provider.Admission

  @type key :: term()
  @type root_id :: String.t()
  @type lease :: %{id: reference(), key: key(), server: GenServer.server()}

  @default_interval :timer.minutes(1)

  @doc """
  Starts a limiter. See `Lemieux.Supervisor` for mount-local configuration.

  Options: `:max_concurrency` (default 8), `:tokens_per_interval` (default
  `:infinity`), `:interval_ms` (default one minute), `:name`, and `:clock` — a
  `Lemieux.Clock` that every cooldown, refill window and wake-up is measured
  on (the real clock when omitted; a test passes a `Lemieux.Clock.Manual`).
  """
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Checks out a monitored lease, waiting fairly until capacity exists."
  @spec checkout(
          server :: GenServer.server(),
          key :: key(),
          root_id :: root_id(),
          estimated_tokens :: non_neg_integer()
        ) :: {:ok, lease()} | {:error, {:request_exceeds_token_limit, pos_integer()}}
  @impl Lemieux.Provider.Admission
  def checkout(server, key, root_id, estimated_tokens)
      when is_binary(root_id) and is_integer(estimated_tokens) and estimated_tokens >= 0 do
    GenServer.call(server, {:checkout, key, root_id, estimated_tokens}, :infinity)
  end

  @doc "Reports actual token usage for a live lease before it is released."
  @spec reconcile(lease :: lease(), actual_tokens :: non_neg_integer()) :: :ok
  @impl Lemieux.Provider.Admission
  def reconcile(%{server: server} = lease, actual_tokens)
      when is_integer(actual_tokens) and actual_tokens >= 0 do
    GenServer.cast(server, {:reconcile, lease, actual_tokens})
  end

  @doc "Releases a provider lease. Duplicate releases are harmless."
  @spec release(lease :: lease()) :: :ok
  @impl Lemieux.Provider.Admission
  def release(%{server: server} = lease), do: GenServer.cast(server, {:release, lease})

  @doc "Prevents new grants for `key` until `retry_after_ms` elapses."
  @spec penalize(server :: GenServer.server(), key :: key(), retry_after_ms :: non_neg_integer()) ::
          :ok
  @impl Lemieux.Provider.Admission
  def penalize(server, key, retry_after_ms)
      when is_integer(retry_after_ms) and retry_after_ms >= 0 do
    GenServer.cast(server, {:penalize, key, retry_after_ms})
  end

  @doc "Returns bounded live admission state for operations and tests."
  @spec snapshot(server :: GenServer.server()) :: map()
  def snapshot(server), do: GenServer.call(server, :snapshot)

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       max_concurrency: positive!(opts, :max_concurrency, 8),
       token_limit: token_limit(opts),
       interval_ms: positive!(opts, :interval_ms, @default_interval),
       clock: Keyword.get(opts, :clock),
       buckets: %{},
       monitors: %{}
     }}
  end

  @impl GenServer
  def handle_call({:checkout, _key, _root_id, tokens}, _from, %{token_limit: limit} = state)
      when is_integer(limit) and tokens > limit do
    {:reply, {:error, {:request_exceeds_token_limit, limit}}, state}
  end

  def handle_call({:checkout, key, root_id, tokens}, from, state) do
    {bucket, state} = bucket(state, key)

    owner = elem(from, 0)
    monitor = Process.monitor(owner)
    request = %{from: from, owner: owner, root_id: root_id, tokens: tokens, monitor: monitor}

    # There is exactly one map entry per nonempty root queue. Walking
    # every queue for its length on each admission made a burst of N
    # waiting sessions do quadratic work on this one shared process.
    empty? = map_size(bucket.queues) == 0

    if empty? and grantable?(state, bucket, tokens) do
      {bucket, state, lease} = grant(state, bucket, key, request)
      {:reply, {:ok, lease}, put_bucket(state, key, bucket)}
    else
      state = put_in(state.monitors[monitor], {:queued, key, root_id})
      bucket = enqueue(bucket, request)
      # The first in line is responsible for arming the refill timer.
      bucket = if empty?, do: wake_for_tokens(state, bucket, key, tokens), else: bucket
      {:noreply, put_bucket(state, key, bucket)}
    end
  end

  def handle_call(:snapshot, _from, state) do
    buckets =
      Map.new(state.buckets, fn {key, bucket} ->
        {key,
         %{
           active: map_size(bucket.active),
           queued: queued_count(bucket),
           available_tokens: bucket.available_tokens,
           blocked_until: bucket.blocked_until
         }}
      end)

    {:reply, %{max_concurrency: state.max_concurrency, buckets: buckets}, state}
  end

  @impl GenServer
  def handle_cast({:reconcile, %{id: id, key: key}, actual_tokens}, state) do
    # A late report must not insert a nil lease. Even a nil value counts
    # against the concurrency limit and no owner remains to release it.
    case state.buckets do
      %{^key => %{active: %{^id => lease}}} ->
        {:noreply, put_in(state.buckets[key].active[id], %{lease | actual_tokens: actual_tokens})}

      _released ->
        {:noreply, state}
    end
  end

  def handle_cast({:release, %{id: id, key: key}}, state) do
    {:noreply, state |> release(key, id) |> dispatch(key)}
  end

  def handle_cast({:penalize, _key, 0}, state), do: {:noreply, state}

  def handle_cast({:penalize, key, retry_after_ms}, state) do
    {bucket, state} = bucket(state, key)
    current = now(state)
    blocked_until = current + retry_after_ms

    if blocked_until > max(current, bucket.blocked_until) do
      Clock.send_after(state.clock, self(), {:dispatch, key}, retry_after_ms)
      {:noreply, put_bucket(state, key, %{bucket | blocked_until: blocked_until})}
    else
      {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({:dispatch, key}, state) do
    case fetch_bucket(state, key) do
      {:ok, bucket} -> {:noreply, do_dispatch(state, key, woken(state, bucket))}
      :error -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, monitor) do
      {nil, monitors} ->
        {:noreply, %{state | monitors: monitors}}

      {{:active, key, lease_id}, monitors} ->
        state = %{state | monitors: monitors}
        {:noreply, state |> release(key, lease_id, false) |> dispatch(key)}

      {{:queued, key, root_id}, monitors} ->
        state = %{state | monitors: monitors}
        {:noreply, state |> remove_queued(key, root_id, monitor) |> dispatch(key)}
    end
  end

  defp dispatch(state, key) do
    case fetch_bucket(state, key) do
      {:ok, bucket} -> do_dispatch(state, key, bucket)
      :error -> state
    end
  end

  defp do_dispatch(state, key, bucket) when map_size(bucket.active) >= state.max_concurrency,
    do: put_bucket(state, key, bucket)

  defp do_dispatch(state, key, bucket) do
    case next(bucket) do
      {nil, bucket} ->
        finalize_idle_bucket(state, key, bucket)

      {request, remaining} ->
        if grantable?(state, bucket, request.tokens) do
          {remaining, state, lease} = grant(state, remaining, key, request)
          GenServer.reply(request.from, {:ok, lease})
          do_dispatch(state, key, remaining)
        else
          # Only a grant consumes a turn in the round-robin. Re-inserting
          # the head on a failed attempt could move a whole root to the back.
          put_bucket(state, key, wake_for_tokens(state, bucket, key, request.tokens))
        end
    end
  end

  defp finalize_idle_bucket(state, key, bucket) do
    cond do
      evictable?(state, bucket) ->
        delete_bucket(state, key)

      idle_and_refilling?(state, bucket) ->
        put_bucket(state, key, arm_wake(state, bucket, key, state.token_limit))

      true ->
        put_bucket(state, key, bucket)
    end
  end

  defp evictable?(state, bucket) do
    map_size(bucket.active) == 0 and map_size(bucket.queues) == 0 and
      now(state) >= bucket.blocked_until and full_tokens?(state, bucket) and
      is_nil(bucket.wake_at)
  end

  defp idle_and_refilling?(state, bucket) do
    map_size(bucket.active) == 0 and map_size(bucket.queues) == 0 and
      now(state) >= bucket.blocked_until and not full_tokens?(state, bucket)
  end

  defp full_tokens?(%{token_limit: :infinity}, _bucket), do: true
  defp full_tokens?(%{token_limit: limit}, %{available_tokens: available}), do: available >= limit

  defp grant(state, bucket, key, request) do
    lease = %{
      id: make_ref(),
      key: key,
      server: self(),
      owner: request.owner,
      monitor: request.monitor,
      estimated_tokens: request.tokens,
      actual_tokens: nil
    }

    bucket = %{
      bucket
      | active: Map.put(bucket.active, lease.id, lease),
        available_tokens: spend(bucket.available_tokens, request.tokens)
    }

    monitors = Map.put(state.monitors, request.monitor, {:active, key, lease.id})
    {bucket, %{state | monitors: monitors}, Map.take(lease, [:id, :key, :server])}
  end

  defp release(state, key, lease_id, demonitor? \\ true) do
    case fetch_bucket(state, key) do
      {:ok, bucket} -> release_from_bucket(state, key, bucket, lease_id, demonitor?)
      :error -> state
    end
  end

  defp release_from_bucket(state, key, bucket, lease_id, demonitor?) do
    case Map.pop(bucket.active, lease_id) do
      {nil, _active} ->
        state

      {lease, active} ->
        if demonitor?, do: Process.demonitor(lease.monitor, [:flush])
        monitors = Map.delete(state.monitors, lease.monitor)
        actual = lease.actual_tokens || lease.estimated_tokens

        available =
          reconcile_tokens(bucket.available_tokens, lease.estimated_tokens, actual, state)

        put_bucket(%{state | monitors: monitors}, key, %{
          bucket
          | active: active,
            available_tokens: available
        })
    end
  end

  # The monitor indexes the affected root and is the request identity.
  # A cancelled caller need not rebuild any other root's request queue.
  defp remove_queued(state, key, root, monitor) do
    case fetch_bucket(state, key) do
      {:ok, bucket} ->
        queue = :queue.delete_with(&(&1.monitor == monitor), Map.fetch!(bucket.queues, root))

        bucket =
          if :queue.is_empty(queue) do
            %{
              bucket
              | queues: Map.delete(bucket.queues, root),
                roots: :queue.delete(root, bucket.roots)
            }
          else
            %{bucket | queues: Map.put(bucket.queues, root, queue)}
          end

        put_bucket(state, key, bucket)

      :error ->
        state
    end
  end

  defp fetch_bucket(state, key) do
    case Map.fetch(state.buckets, key) do
      {:ok, bucket} -> {:ok, refill(state, bucket)}
      :error -> :error
    end
  end

  defp bucket(state, key) do
    case fetch_bucket(state, key) do
      {:ok, bucket} ->
        {bucket, state}

      :error ->
        bucket = %{
          active: %{},
          queues: %{},
          roots: :queue.new(),
          available_tokens: state.token_limit,
          last_refill: now(state),
          blocked_until: now(state),
          wake_at: nil
        }

        {bucket, put_bucket(state, key, bucket)}
    end
  end

  defp put_bucket(state, key, bucket), do: put_in(state.buckets[key], bucket)
  defp delete_bucket(state, key), do: %{state | buckets: Map.delete(state.buckets, key)}

  # A request short only of tokens has nothing else coming to wake it. No
  # lease is active to release, no penalty timer is pending, and the bucket
  # refills by arithmetic on its next access rather than by a message — so on
  # a quiet key the request waited until some unrelated checkout or release
  # happened to touch it, which could be never. The bucket arms one timer for
  # the instant enough tokens will have accrued. A request that is waiting on
  # concurrency is woken by the next release, and one waiting on a penalty by
  # the penalty's own timer, so neither arms another.
  defp wake_for_tokens(state, bucket, key, tokens) do
    short_of_tokens? =
      map_size(bucket.active) < state.max_concurrency and now(state) >= bucket.blocked_until and
        not enough_tokens?(bucket.available_tokens, tokens)

    if short_of_tokens?, do: arm_wake(state, bucket, key, tokens), else: bucket
  end

  defp arm_wake(state, bucket, key, tokens) do
    missing = tokens - bucket.available_tokens
    delay = max(ceil(missing * state.interval_ms / state.token_limit), 1)
    wake_at = now(state) + delay

    # One pending wake-up per key is enough: an earlier one re-evaluates the
    # queue when it fires and arms again if the head still has to wait.
    if bucket.wake_at && bucket.wake_at <= wake_at do
      bucket
    else
      Clock.send_after(state.clock, self(), {:dispatch, key}, delay)
      %{bucket | wake_at: wake_at}
    end
  end

  defp woken(state, %{wake_at: wake_at} = bucket) when is_integer(wake_at) do
    if now(state) >= wake_at, do: %{bucket | wake_at: nil}, else: bucket
  end

  defp woken(_state, bucket), do: bucket

  defp grantable?(state, bucket, tokens) do
    map_size(bucket.active) < state.max_concurrency and now(state) >= bucket.blocked_until and
      enough_tokens?(bucket.available_tokens, tokens)
  end

  defp enqueue(bucket, request) do
    new_root? = not Map.has_key?(bucket.queues, request.root_id)
    queue = :queue.in(request, Map.get(bucket.queues, request.root_id, :queue.new()))
    roots = if new_root?, do: :queue.in(request.root_id, bucket.roots), else: bucket.roots
    %{bucket | queues: Map.put(bucket.queues, request.root_id, queue), roots: roots}
  end

  defp next(bucket) do
    case :queue.out(bucket.roots) do
      {:empty, _roots} ->
        {nil, bucket}

      {{:value, root}, roots} ->
        queue = Map.fetch!(bucket.queues, root)
        {{:value, request}, queue} = :queue.out(queue)

        if :queue.is_empty(queue) do
          {request, %{bucket | roots: roots, queues: Map.delete(bucket.queues, root)}}
        else
          {request,
           %{bucket | roots: :queue.in(root, roots), queues: Map.put(bucket.queues, root, queue)}}
        end
    end
  end

  defp queued_count(bucket),
    do: Enum.reduce(bucket.queues, 0, fn {_root, queue}, total -> total + :queue.len(queue) end)

  defp refill(%{token_limit: :infinity}, bucket), do: bucket

  defp refill(state, bucket) do
    current = now(state)
    elapsed = max(current - bucket.last_refill, 0)
    restored = state.token_limit * elapsed / state.interval_ms
    available = min(bucket.available_tokens + restored, state.token_limit)
    %{bucket | available_tokens: available, last_refill: current}
  end

  defp enough_tokens?(:infinity, _tokens), do: true
  defp enough_tokens?(available, tokens), do: available >= tokens
  defp spend(:infinity, _tokens), do: :infinity
  defp spend(available, tokens), do: available - tokens

  defp reconcile_tokens(:infinity, _estimated, _actual, _state), do: :infinity

  defp reconcile_tokens(available, estimated, actual, state),
    do: min(available + estimated - actual, state.token_limit)

  defp token_limit(opts) do
    case Keyword.get(opts, :tokens_per_interval, :infinity) do
      :infinity ->
        :infinity

      value when is_integer(value) and value > 0 ->
        value

      value ->
        raise ArgumentError,
              ":tokens_per_interval must be a positive integer or :infinity, got: #{inspect(value)}"
    end
  end

  defp positive!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value > 0 -> value
      value -> raise ArgumentError, ":#{key} must be a positive integer, got: #{inspect(value)}"
    end
  end

  defp now(state), do: Clock.now_ms(state.clock)
end
