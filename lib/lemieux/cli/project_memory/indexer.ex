defmodule Lemieux.CLI.ProjectMemory.Indexer do
  @moduledoc false
  use GenServer, restart: :temporary

  alias Lemieux.CLI.ProjectMemory.{Encoder, Index}
  alias Lemieux.Extensions.AgentMemory.Tool
  alias Lemieux.Supervisor, as: Sup

  # Only the CLI mounts this child, after the session actually started.
  # Preparation, explain and embedded supervisors leave no worker behind.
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

  @spec find(runtime :: atom(), session :: pid()) :: {:ok, pid()} | :none
  def find(runtime, session) do
    case Registry.lookup(Sup.background_registry(runtime), {__MODULE__, session}) do
      [{pid, _}] -> {:ok, pid}
      [] -> :none
    end
  end

  @spec changed(runtime :: atom(), session :: pid()) :: :ok
  def changed(runtime, session) do
    case find(runtime, session) do
      {:ok, pid} -> GenServer.cast(pid, :changed)
      :none -> :ok
    end
  end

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
      timer: nil,
      pending: false,
      stamp: nil,
      backoff: 2_000
    }

    {:ok, schedule(state, 0)}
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
    completed(result, %{state | task: nil})
  end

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
