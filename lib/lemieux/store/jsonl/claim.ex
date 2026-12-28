defmodule Lemieux.Store.JSONL.Claim do
  @moduledoc false
  use GenServer

  alias Lemieux.Store.JSONL

  # A killed worker cannot run an after clause. Another terminal can see
  # our VM is alive but cannot tell which of its workers have gone away.
  # Have an unlinked owner monitor the worker and drop its cross-VM claim
  # on cancellation too. JSONL can still reclaim a dead VM's claim.
  @doc "Acquires the named claim in a transcript directory."
  @spec acquire(directory :: Path.t(), name :: String.t()) :: {:ok, map()} | {:error, term()}
  def acquire(directory, name) do
    with {:ok, guard} <- GenServer.start(__MODULE__, self()) do
      GenServer.call(guard, {:claim, %{dir: directory}, name}, :infinity)
    end
  end

  @doc "Briefly retries a contended claim or journal open. Other errors return immediately."
  @spec retry_locked(operation :: (-> result)) :: result | {:error, :busy} when result: term()
  def retry_locked(operation), do: retry_locked(operation, 20)

  defp retry_locked(_operation, 0), do: {:error, :busy}

  defp retry_locked(operation, attempts) do
    case operation.() do
      {:error, {:locked, _owner}} ->
        Process.sleep(5)
        retry_locked(operation, attempts - 1)

      result ->
        result
    end
  end

  @doc "Releases the acquired transcript claim."
  @spec release(claim :: map()) :: :ok
  def release(%{guard: guard}), do: GenServer.stop(guard)

  @impl true
  def init(worker), do: {:ok, %{ref: Process.monitor(worker)}}

  @impl true
  def handle_call({:claim, store, name}, _from, state) do
    case JSONL.lock(store, name) do
      {:ok, token} ->
        claim = Map.put(token, :guard, self())
        {:reply, {:ok, claim}, Map.merge(state, %{store: store, name: name, token: token})}

      error ->
        {:stop, :normal, error, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{ref: ref} = state), do: {:stop, :normal, state}

  @impl true
  def terminate(_, %{token: token} = state), do: JSONL.unlock(state.store, state.name, token)
  def terminate(_, _), do: :ok
end
