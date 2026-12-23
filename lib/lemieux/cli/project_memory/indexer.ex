defmodule Lemieux.CLI.ProjectMemory.Indexer do
  @moduledoc false
  use GenServer, restart: :temporary

  alias Lemieux.CLI.ProjectMemory.{Encoder, Index}
  alias Lemieux.Extensions.AgentMemory.Tool
  alias Lemieux.Supervisor, as: Sup

  # Only the CLI mounts this child, after the session actually started.
  # Preparation, explain and embedded supervisors leave no worker behind.
  @doc "Starts indexing for the session when its settings allow it."
  @spec start(session :: pid(), opts :: keyword()) :: :ok
  def start(session, opts) do
    encoder = Enum.find_value(opts[:harness].tools || [], &configured/1)

    if encoder do
      runtime = opts[:supervisor]
      job = {runtime, session, %{encoder | session: session}}
      # An unavailable optional worker must never abort a session.
      DynamicSupervisor.start_child(Sup.background_supervisor(runtime), {__MODULE__, job})
    end

    :ok
  end

  defp configured(%Tool{controls: %{encoder: %Encoder{} = encoder}}), do: encoder
  defp configured(_), do: nil

  @doc "Looks up the runtime's indexer for one session."
  @spec find(runtime :: atom(), session :: pid()) :: {:ok, pid()} | :none
  def find(runtime, session) do
    case Registry.lookup(Sup.background_registry(runtime), {__MODULE__, session}) do
      [{pid, _}] -> {:ok, pid}
      [] -> :none
    end
  end

  @doc "Notifies the session indexer of a source change."
  @spec changed(runtime :: atom(), session :: pid()) :: :ok
  def changed(runtime, session) do
    case find(runtime, session) do
      {:ok, pid} -> GenServer.cast(pid, :changed)
      :none -> :ok
    end
  end

  # The screen already dispatches command work outside the render loop.
  # Keep the caller waiting for a real result, while the indexer remains
  # responsive to cancellation and to the session going away.
  @doc "Requests a rebuild or cancellation from the session indexer."
  @spec repair(runtime :: atom(), session :: pid(), action :: :reindex | :cancel) ::
          {:ok, map()} | {:error, term()}
  def repair(runtime, session, action) do
    case find(runtime, session) do
      {:ok, pid} -> GenServer.call(pid, action, :infinity)
      :none -> {:error, :no_encoder}
    end
  catch
    :exit, {_, {GenServer, :call, _}} -> {:error, :cancelled}
  end

  @doc "Starts the worker bound to a particular runtime, session and encoder."
  @spec start_link(job :: {atom(), pid(), Encoder.t()}) :: GenServer.on_start()
  def start_link({runtime, session, _} = job) do
    name = {:via, Registry, {Sup.background_registry(runtime), {__MODULE__, session}}}
    GenServer.start_link(__MODULE__, job, name: name)
  end

  @impl true
  def init({runtime, session, encoder}) do
    state = %{
      session: Process.monitor(session),
      supervisor: Sup.task_supervisor(runtime),
      encoder: encoder,
      task: nil,
      repair: nil,
      timer: nil,
      pending: false,
      stamp: nil,
      backoff: 2_000
    }

    {:ok, schedule(state, 0)}
  end

  @impl true
  def handle_call(:reindex, _, %{repair: repair} = state) when not is_nil(repair),
    do: {:reply, {:error, :indexing}, state}

  def handle_call(:reindex, from, %{task: nil} = state),
    do: {:noreply, start_repair(state, from)}

  # A normal refresh may be finishing just as the command arrives.
  # Never kill that refresh or start a second encoder for the same session.
  def handle_call(:reindex, from, state),
    do: {:noreply, %{state | repair: {:queued, from}}}

  def handle_call(:cancel, _, %{repair: nil} = state),
    do: {:reply, {:error, :not_running}, state}

  def handle_call(:cancel, _, %{repair: {:queued, caller}} = state) do
    GenServer.reply(caller, {:error, :cancelled})
    {:reply, {:error, :cancelled}, %{state | repair: nil}}
  end

  def handle_call(:cancel, _, %{repair: {:running, caller}} = state) do
    result = Task.shutdown(state.task, :brutal_kill)
    state = %{state | task: nil, repair: nil}

    case result do
      {:ok, finished} ->
        GenServer.reply(caller, finished)
        {:reply, {:error, :not_running}, schedule(state, 50)}

      _ ->
        GenServer.reply(caller, {:error, :cancelled})
        {:reply, {:error, :cancelled}, schedule(state, 3_000)}
    end
  end

  defp start_repair(state, from) do
    if state.timer, do: Process.cancel_timer(state.timer)
    encoder = state.encoder
    task = Task.Supervisor.async(state.supervisor, fn -> Index.reindex(encoder) end)
    %{state | task: task, repair: {:running, from}, timer: nil, pending: false}
  end

  @impl true
  def handle_cast(:changed, %{task: nil} = state), do: {:noreply, schedule(state, 50)}
  def handle_cast(:changed, state), do: {:noreply, %{state | pending: true}}

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{session: ref} = state) do
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    {:stop, :normal, state}
  end

  def handle_info({:timeout, ref, :refresh}, %{timer: ref, task: nil} = state) do
    %{encoder: encoder, stamp: stamp} = state
    task = Task.Supervisor.async(state.supervisor, fn -> Index.refresh(encoder, stamp) end)
    {:noreply, %{state | task: task, timer: nil, pending: false}}
  end

  def handle_info({:timeout, _, :refresh}, state), do: {:noreply, state}

  def handle_info({ref, result}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    finish_task(result, %{state | task: nil})
  end

  defp finish_task(_, %{repair: {:queued, caller}} = state),
    do: {:noreply, start_repair(state, caller)}

  defp finish_task(result, %{repair: {:running, caller}} = state) do
    GenServer.reply(caller, result)
    completed(result, %{state | repair: nil})
  end

  defp finish_task(result, state), do: completed(result, state)

  defp completed({:error, :disabled}, state), do: {:stop, :normal, state}

  defp completed({:ok, stamp}, state) do
    delay = if state.pending, do: 50, else: 3_000
    {:noreply, schedule(%{state | stamp: stamp, backoff: 2_000}, delay)}
  end

  defp completed({:error, reason}, state) when reason in [:stale, :busy, :indexing],
    do: {:noreply, schedule(state, 500)}

  defp completed(_, state) do
    {:noreply, schedule(%{state | backoff: min(60_000, 2 * state.backoff)}, state.backoff)}
  end

  defp schedule(state, delay) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: :erlang.start_timer(delay, self(), :refresh)}
  end
end
