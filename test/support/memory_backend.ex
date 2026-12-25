defmodule LemieuxTest.MemoryBackend do
  @moduledoc false
  @behaviour Lemieux.Memory.Backend

  # Exercise the real scope, serialization and revision checks without
  # making ranking tests compete for the VM's file server.
  @spec start!() :: Lemieux.Memory.Backend.t()
  def start! do
    pid = ExUnit.Callbacks.start_supervised!({Agent, fn -> %{} end}, id: __MODULE__)
    {__MODULE__, pid}
  end

  @impl true
  def transact(pid, scope, change) do
    Agent.get_and_update(pid, fn state ->
      case change.(state[scope]) do
        {:ok, bytes, reply} -> {reply, Map.put(state, scope, bytes)}
        error -> {error, state}
      end
    end)
  end
end
