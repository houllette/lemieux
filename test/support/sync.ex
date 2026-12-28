defmodule LemieuxTest.Sync do
  @moduledoc false
  import ExUnit.Assertions

  @doc "A claim guardian must outlive a killed worker and release its lock before exiting."
  @spec assert_lock_released_on_kill(pid :: pid(), monitor :: reference(), lock_path :: Path.t()) ::
          false
  def assert_lock_released_on_kill(pid, monitor, lock_path) do
    assert File.exists?(lock_path)
    holder = lock_path |> File.read!() |> JSON.decode!()
    guard = holder["process"] |> String.to_charlist() |> :erlang.list_to_pid()
    assert guard != pid
    guard_monitor = Process.monitor(guard)

    kill_and_wait(pid, monitor)
    assert_receive {:DOWN, ^guard_monitor, :process, ^guard, :normal}
    refute File.exists?(lock_path)
  end

  @spec kill_and_wait(pid :: pid()) :: tuple()
  def kill_and_wait(pid), do: kill_and_wait(pid, Process.monitor(pid))

  @spec kill_and_wait(pid :: pid(), monitor :: reference()) :: tuple()
  def kill_and_wait(pid, monitor) do
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
  end

  @doc "Monitors a held process before another process is allowed to stop it."
  @spec monitor(pid :: pid()) :: reference()
  def monitor(pid) do
    ref = Process.monitor(pid)

    # A monitor and a stop from a different sender can arrive in either
    # order. A synchronous request to the same target follows our monitor,
    # so we can release the owner without racing a spurious :noproc.
    assert {:monitored_by, observers} = Process.info(pid, :monitored_by)
    assert self() in observers
    ref
  end

  @doc """
  Waits for an OTP state transition; predicates must be pure and never call the server.
  An optional trigger runs after observer registration and the initial snapshot,
  so releasing an expensive transition cannot block installation of its observer.
  """
  @spec state(server :: GenServer.server(), predicate :: (term() -> boolean())) :: :ok
  @spec state(
          server :: GenServer.server(),
          predicate :: (term() -> boolean()),
          trigger :: (-> term())
        ) :: :ok
  def state(server, predicate, trigger \\ fn -> :ok end) do
    owner = self()
    ref = make_ref()

    observer = fn
      _, {:noreply, state}, _ -> observed(state, predicate, owner, ref)
      _, {:out, _reply, _from, state}, _ -> observed(state, predicate, owner, ref)
      acc, _event, _ -> acc
    end

    :ok = :sys.install(server, {ref, observer, nil})

    try do
      # Install before reading: a transition between these two operations is
      # either in the snapshot or in our mailbox, so it cannot be missed. The
      # wait is the suite's default (test/test_helper.exs), like every wait for
      # an event: a shorter one of its own is what fails first under load.
      current = :sys.get_state(server)
      trigger.()

      unless predicate.(current) do
        assert_receive {:state_reached, ^ref}
      end

      :ok
    after
      # The state was reached, or the wait above has already failed; taking
      # the hook off again must not turn either into a timeout of its own. A
      # screen starting a session on a loaded runner answered this system
      # message late once (CI, Elixir floor, 2026-10-06), and the test failed
      # here after its state had been observed. A hook left on a server the
      # test is finished with sends to a process that is gone, which is
      # harmless.
      try do
        :sys.remove(server, ref, 30_000)
      catch
        :exit, _reason -> :ok
      end

      flush(ref)
    end
  end

  @doc """
  Register a server that exits on its first call, without replying.
  Await the task to check which request actually reached the server.
  """
  @spec exit_on_call(registry :: atom(), key :: term()) :: Task.t()
  def exit_on_call(registry, key) do
    owner = self()

    task =
      Task.async(fn ->
        {:ok, _} = Registry.register(registry, key, nil)
        send(owner, {:registered, self()})

        receive do
          {:"$gen_call", _from, request} -> request
        end
      end)

    pid = task.pid
    assert_receive {:registered, ^pid}
    task
  end

  @doc "Waits for the registry to process the terminated owner's exit signal."
  @spec unregistered(registry :: atom(), key :: term()) :: :ok
  def unregistered(registry, key) do
    for {_, partition, _, _} <- Supervisor.which_children(registry) do
      state(partition, fn _state -> Registry.lookup(registry, key) == [] end)
    end

    assert Registry.lookup(registry, key) == []
    :ok
  end

  defp observed(state, predicate, owner, ref) do
    if predicate.(state) do
      send(owner, {:state_reached, ref})
      :done
    end
  end

  defp flush(ref) do
    receive do
      {:state_reached, ^ref} -> :ok
    after
      0 -> :ok
    end
  end
end
