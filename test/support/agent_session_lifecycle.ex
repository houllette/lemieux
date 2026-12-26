defmodule LemieuxTest.AgentSessionLifecycle do
  @moduledoc false

  alias Lemieux.Benchmark.Runtime.Native
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.Memory

  @spec run(root :: Path.t(), adapter :: :agent | :native) :: {term(), term()}
  def run(root, adapter) do
    supervisor = supervisor(adapter)
    nil = Process.whereis(supervisor)
    fast = launch(root, adapter, :fast)
    slow = launch(root, adapter, :slow)

    first = finish(fast)
    # Let the supervisor process the first worker's exit before its peer
    # finishes. A linked convenience runtime would take that peer down.
    :sys.get_state(supervisor)
    {first, finish(slow)}
  end

  defp supervisor(:agent), do: Lemieux.Agent.SessionSupervisor
  defp supervisor(:native), do: Lemieux.Benchmark.NativeSupervisor

  defp launch(root, adapter, label) do
    owner = self()

    {_, ref} =
      spawn_monitor(fn ->
        # Only the runtime is shared. Keep transcript I/O and the separate
        # acquisition deadline out of the first caller's exit ordering.
        {:ok, store} = Memory.new()
        input = %{prompt: "work", cwd: root, timeout_ms: :timer.minutes(1)}

        options = [
          provider: Scripted.new([fn _ -> gate(owner, label) end]),
          model: "test:model",
          store: store,
          acquisition_timeout_ms: input.timeout_ms,
          sessions_dir: Path.join(root, "sessions")
        ]

        send(owner, {label, invoke(adapter, input, options)})
      end)

    # A caller that fails before the provider starts reports its actual
    # outcome. ExUnit bounds the test, including cold startup on a busy host.
    receive do
      {:entered, ^label, provider} -> {label, ref, provider}
      {^label, result} -> raise "#{label} returned before dispatch: #{inspect(result)}"
      {:DOWN, ^ref, :process, _, reason} -> exit(reason)
    end
  end

  defp invoke(:agent, input, options),
    do: Lemieux.Agent.run(Lemieux.Agent.Session, input, options)

  defp invoke(:native, input, options) do
    task = struct!(Lemieux.Benchmark.Task, Map.merge(input, %{id: "task", grader: nil}))
    Native.run(task, options)
  end

  defp gate(owner, label) do
    send(owner, {:entered, label, self()})

    receive do
      :finish -> Scripted.complete(Atom.to_string(label))
    after
      60_000 -> raise "provider was not released"
    end
  end

  defp finish({label, ref, provider}) do
    send(provider, :finish)

    receive do
      {:DOWN, ^ref, :process, _, :normal} ->
        receive do
          {^label, result} -> result
        end

      {:DOWN, ^ref, :process, _, reason} ->
        exit(reason)
    end
  end
end
