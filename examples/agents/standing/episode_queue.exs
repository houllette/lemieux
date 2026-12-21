Code.require_file("episode_work.exs", __DIR__)

defmodule Standing.EpisodeQueue do
  @moduledoc """
  Disposable, host-supervised comparison queue. All limits apply to one
  experiment. Reserve the maximum per attempt on admission, even if the
  worker may later be cancelled or cost is unknown. A lost worker never
  earns a retry. Only the benchmark driver calls drain, outside a turn.
  """
  use GenServer, restart: :temporary

  alias Lemieux.RepositoryContext.Worker
  alias Standing.EpisodeWork

  @spec start_link(options :: keyword()) :: GenServer.on_start()
  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  @spec submit(server :: pid(), work :: EpisodeWork.t(), allowance :: map()) ::
          {:ok, reference()} | {:error, atom()}
  def submit(server, %EpisodeWork{} = work, allowance) do
    GenServer.call(server, {:submit, work, allowance, now()})
  end

  @spec cancel(server :: pid(), ticket :: reference()) :: :ok | {:error, :finished}
  def cancel(server, ticket), do: GenServer.call(server, {:cancel, ticket})

  @spec drain(server :: pid()) :: :ok
  def drain(server), do: GenServer.call(server, :drain, :infinity)

  @spec report(server :: pid()) :: map()
  def report(server), do: GenServer.call(server, :report)

  @spec cache(server :: pid()) :: :ets.tid()
  def cache(server), do: GenServer.call(server, :cache)

  # Never call the queue or join a task on the response path. The host
  # separately bounds all revalidation and ranking under one deadline.
  @spec lookup(cache :: :ets.tid(), job :: EpisodeWork.t()) :: {:ok, list()} | :miss
  def lookup(cache, job) do
    with {:ok, value, _} <- features(cache, job), do: {:ok, value}
  end

  @spec features(cache :: :ets.tid(), job :: EpisodeWork.t()) ::
          {:ok, list(), [String.t()]} | :miss
  def features(cache, job) do
    with [{_, value}] <- :ets.lookup(cache, job.key),
         {:ok, text} <- EpisodeWork.input(job) do
      {:ok, value, Lemieux.Memory.search_terms(text)}
    else
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @impl true
  def format_status(status) do
    Map.new(status, fn {key, _} -> {key, :private} end)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       tasks: Keyword.fetch!(opts, :tasks),
       meter: Keyword.get(opts, :meter, fn _, _ -> :unknown end),
       concurrency: Keyword.fetch!(opts, :concurrency),
       waiting: Keyword.fetch!(opts, :waiting),
       limits: Keyword.fetch!(opts, :limits),
       overrun: false,
       reserved: %{calls: 0, time_ms: 0, tokens: 0, cost_micros: 0},
       table: :ets.new(__MODULE__, [:set, :protected]),
       queue: [],
       running: %{},
       waiters: [],
       reasons: %{},
       events: []
     }}
  end

  @impl true
  def handle_call(:cache, _from, state), do: {:reply, state.table, state}
  def handle_call(:report, _from, state), do: {:reply, summary(state), state}

  def handle_call(:drain, from, state) do
    if idle?(state),
      do: {:reply, :ok, state},
      else: {:noreply, %{state | waiters: [from | state.waiters]}}
  end

  def handle_call({:cancel, ticket}, _from, state) do
    {reply, state} = stop(state, ticket, :cancelled)
    {:reply, reply, advance(state)}
  end

  def handle_call({:submit, job, allowance, start}, _from, state) do
    with :ok <- room(state),
         {:ok, reserved} <- reserve(state, allowance) do
      ticket = make_ref()
      deadline = start + allowance.time_ms * 1000
      timer = Process.send_after(self(), {:deadline, ticket}, remaining(deadline))

      item = %{
        ticket: ticket,
        job: job,
        queued: start,
        deadline: deadline,
        timer: timer,
        allowance: allowance,
        started: nil,
        task: nil,
        bytes: 0
      }

      next = %{state | reserved: reserved, queue: state.queue ++ [item]}
      {:reply, {:ok, ticket}, advance(next)}
    else
      {:error, reason} = error -> {:reply, error, count(state, reason)}
    end
  end

  defp room(state) do
    if map_size(state.running) + length(state.queue) < state.concurrency + state.waiting,
      do: :ok,
      else: {:error, :capacity}
  end

  defp reserve(
         %{overrun: false} = state,
         %{time_ms: ms, tokens: tokens, cost_micros: cost} = allowance
       )
       when ms in 1..60_000 and tokens in 1..1_000_000 and is_integer(cost) and cost >= 0 and
              map_size(allowance) == 3 do
    next = Map.merge(state.reserved, Map.put(allowance, :calls, 1), fn _, a, b -> a + b end)

    if Enum.all?(next, fn {k, n} -> n <= Map.fetch!(state.limits, k) end),
      do: {:ok, next},
      else: {:error, :budget}
  end

  defp reserve(_, _), do: {:error, :budget}

  defp idle?(state), do: state.queue == [] and map_size(state.running) == 0

  defp advance(%{queue: [item | rest], running: active, concurrency: n} = state)
       when map_size(active) < n do
    state = %{state | queue: rest}

    next =
      with true <- not state.overrun or :budget,
           {:ok, text} <- EpisodeWork.input(item.job),
           true <- byte_size(text) <= item.allowance.tokens or :budget,
           true <- remaining(item.deadline) > 0 or :timeout do
        dispatch(state, item, text)
      else
        reason -> settle(state, item, reason)
      end

    advance(next)
  end

  defp advance(state) do
    if idle?(state) do
      Enum.each(state.waiters, &GenServer.reply(&1, :ok))
      %{state | waiters: []}
    else
      state
    end
  end

  defp dispatch(state, item, text) do
    # Keep the host access callbacks and all unselected sources out of the worker.
    engine = item.job.engine
    intent = elem(item.job.target, 0)
    deadline = item.deadline
    started = now()

    task =
      Task.Supervisor.async_nolink(state.tasks, fn ->
        case remaining(deadline) do
          0 -> :timeout
          ms -> run(engine, intent, text, ms)
        end
      end)

    active = %{item | task: task, started: started, bytes: byte_size(text)}
    %{state | running: Map.put(state.running, task.ref, active)}
  rescue
    RuntimeError -> settle(state, item, :unavailable)
  catch
    :exit, _ -> settle(state, item, :unavailable)
  end

  defp run(engine, intent, text, ms) do
    case Worker.run(fn -> EpisodeWork.perform(engine, intent, text) end, ms) do
      {:ok, result} -> result
      {:error, :timeout} -> :timeout
      _ -> :interrupted
    end
  end

  @impl true
  def handle_info({:deadline, ticket}, state) do
    {_, state} = stop(state, ticket, :timeout)
    {:noreply, advance(state)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, state), do: complete(state, ref, :interrupted)
  def handle_info({ref, result}, state) when is_reference(ref), do: complete(state, ref, result)

  # One removal owns settlement. Late timer, DOWN and reply messages
  # cannot apply a second charge or publish a cancelled result.
  defp complete(state, ref, result) do
    case Map.pop(state.running, ref) do
      {nil, _} ->
        {:noreply, state}

      {item, active} ->
        Process.demonitor(ref, [:flush])
        state = settle(%{state | running: active}, item, result)
        {:noreply, advance(state)}
    end
  end

  defp stop(state, ticket, reason) do
    case Enum.find(state.running, fn {_, item} -> item.ticket == ticket end) do
      {ref, item} ->
        Task.shutdown(item.task, :brutal_kill)
        {:ok, settle(%{state | running: Map.delete(state.running, ref)}, item, reason)}

      nil ->
        case Enum.split_with(state.queue, &(&1.ticket == ticket)) do
          {[item], rest} -> {:ok, settle(%{state | queue: rest}, item, reason)}
          _ -> {{:error, :finished}, state}
        end
    end
  end

  defp settle(state, item, result) do
    Process.cancel_timer(item.timer)
    outcome = if match?({:ok, _}, result), do: :ok, else: result

    used =
      if item.started,
        do: bill(state.meter, item.ticket, outcome),
        else: %{tokens: 0, cost_micros: 0}

    # The host must enforce its quote before billing. A broken quote can
    # neither authorize a cache entry nor fund additional queued attempts.
    overrun =
      state.overrun or (used.tokens || 0) > item.allowance.tokens or
        (used.cost_micros || 0) > item.allowance.cost_micros

    reason =
      if overrun and item.started != nil, do: :overrun, else: publish(state.table, item, result)

    finished = now()

    event = %{
      reason: reason,
      call: item.started != nil,
      bytes: item.bytes,
      lag_us: (item.started || finished) - item.queued,
      elapsed_us: finished - item.queued,
      tokens: used.tokens,
      cost_micros: used.cost_micros
    }

    count(%{state | events: [event | state.events], overrun: overrun}, reason)
  end

  defp publish(table, item, {:ok, result}) do
    with {:ok, _} <- EpisodeWork.input(item.job),
         true <- now() < item.deadline or :timeout do
      :ets.insert(table, {item.job.key, result})
      :ok
    end
  end

  defp publish(_, _, reason), do: reason

  defp bill(meter, id, reason) do
    case meter.(id, reason) do
      %{tokens: n, cost_micros: cost} = used
      when (is_nil(n) or (is_integer(n) and n >= 0)) and
             (is_nil(cost) or (is_integer(cost) and cost >= 0)) ->
        used

      _ ->
        %{tokens: nil, cost_micros: nil}
    end
  rescue
    _ -> %{tokens: nil, cost_micros: nil}
  catch
    _, _ -> %{tokens: nil, cost_micros: nil}
  end

  defp count(state, reason),
    do: %{state | reasons: Map.update(state.reasons, reason, 1, &(&1 + 1))}

  defp now, do: System.monotonic_time(:microsecond)
  defp remaining(deadline), do: max(0, div(deadline - now() + 999, 1000))

  defp summary(state) do
    events = state.events

    %{
      calls: Enum.count(events, & &1.call),
      reserved: state.reserved,
      reasons: state.reasons,
      spent_micros: Enum.sum(Enum.map(events, &(&1.cost_micros || 0))),
      unknown_costs: Enum.count(events, &is_nil(&1.cost_micros)),
      observed_tokens: Enum.sum(Enum.map(events, &(&1.tokens || 0))),
      unknown_tokens: Enum.count(events, &is_nil(&1.tokens)),
      input_bytes: Enum.sum(Enum.map(events, & &1.bytes)),
      samples: events,
      cache_bytes: :ets.info(state.table, :memory) * :erlang.system_info(:wordsize)
    }
  end

  @impl true
  def terminate(_reason, state) do
    for {_, item} <- state.running, do: Task.shutdown(item.task, :brutal_kill)
    :ok
  end
end
