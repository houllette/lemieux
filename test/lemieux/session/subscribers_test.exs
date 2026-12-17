defmodule Lemieux.Session.SubscribersTest do
  use ExUnit.Case, async: true

  alias Lemieux.Session.Subscribers

  test "adding and removing a watcher is idempotent" do
    watcher = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> if Process.alive?(watcher), do: Process.exit(watcher, :kill) end)

    subscribers = Subscribers.new(watcher)
    ref = Map.fetch!(subscribers.refs, watcher)

    subscribers = Subscribers.add(subscribers, watcher)
    assert subscribers.refs == %{watcher => ref}

    subscribers = subscribers |> Subscribers.remove(watcher) |> Subscribers.remove(watcher)
    assert subscribers.pids == MapSet.new()
    assert subscribers.refs == %{}
  end

  test "private aliases see either all events or just the ones needed to assemble a result" do
    result = :erlang.alias()
    stream = :erlang.alias()

    subscribers =
      Subscribers.new(nil)
      |> Subscribers.watch(self(), {result, :result})
      |> Subscribers.watch(self(), {stream, :events})

    refute Subscribers.empty?(subscribers)

    for event <- [{:text_delta, "x"}, {:thinking_delta, "y"}, {:tool_call, %{name: "read"}}] do
      :ok = Subscribers.broadcast(subscribers, "id", event)
      assert_received {^stream, "id", ^event}
      refute_received {^result, "id", ^event}
    end

    for event <- [{:entry, :fact}, {:error, :failed}, {:finished, :error}] do
      :ok = Subscribers.broadcast(subscribers, "id", event)
      assert_received {^stream, "id", ^event}
      assert_received {^result, "id", ^event}
    end

    subscribers = Subscribers.unwatch(subscribers, stream)
    :ok = Subscribers.broadcast(subscribers, "id", {:entry, :last})
    refute_received {^stream, _, _}
    assert_received {^result, "id", {:entry, :last}}
    assert Subscribers.empty?(Subscribers.unwatch(subscribers, result))
    assert :erlang.unalias(result)
    assert :erlang.unalias(stream)
  end

  test "slow watchers lose reconstructible deltas but not durable events" do
    watcher =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> if Process.alive?(watcher), do: Process.exit(watcher, :kill) end)

    Enum.each(1..1_000, &send(watcher, {:noise, &1}))
    assert {:message_queue_len, 1_000} = Process.info(watcher, :message_queue_len)

    subscribers = Subscribers.new(watcher)
    assert :ok = Subscribers.broadcast(subscribers, "session", {:text_delta, %{text: "late"}})
    delta = {:tool_call_delta, %{id: "entry", name: "read", bytes: 10, head: "snapshot"}}
    assert :ok = Subscribers.broadcast(subscribers, "session", delta)

    durable = [
      {:tool_call, %{name: "read"}},
      {:tool_approval, %{id: "call"}},
      {:entry, :durable},
      {:error, :failed},
      {:finished, :stop}
    ]

    Enum.each(durable, &Subscribers.broadcast(subscribers, "session", &1))

    {:messages, messages} = Process.info(watcher, :messages)
    refute {:lemieux, "session", {:text_delta, %{text: "late"}}} in messages
    refute {:lemieux, "session", delta} in messages
    assert for({:lemieux, "session", event} <- messages, do: event) == durable
  end
end
