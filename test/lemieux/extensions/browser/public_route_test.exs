defmodule Lemieux.Extensions.Browser.PublicRouteTest do
  use ExUnit.Case, async: true
  alias Lemieux.Extensions.Browser.PublicRoute

  @local {127, 0, 0, 1}
  @opts [:binary, active: false]

  setup do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    {:ok, listener} = :gen_tcp.listen(0, [ip: @local] ++ @opts)
    {:ok, port} = :inet.port(listener)
    parent = self()

    # An address can be checked without actually touching the internet.
    connect = fn ip, requested ->
      send(parent, {:connect, ip, requested})
      :gen_tcp.connect(@local, port, @opts, 5_000)
    end

    owner =
      Task.async(fn ->
        {:ok, route} = PublicRoute.listen(__MODULE__, connect)
        send(parent, {:ready, route})

        receive do
          :close -> :ok
        end
      end)

    assert_receive {:ready, route}
    %{listener: listener, owner: owner, route: route}
  end

  defp handshake(route) do
    {:ok, socket} = :gen_tcp.connect(@local, route, @opts, 5_000)
    :ok = :gen_tcp.send(socket, <<5, 1, 0>>)
    assert {:ok, <<5, 0>>} = :gen_tcp.recv(socket, 2, 5_000)
    socket
  end

  defp request(route, host, port) do
    socket = handshake(route)
    :ok = :gen_tcp.send(socket, <<5, 1, 0, 3, byte_size(host), host::binary, port::16>>)
    socket
  end

  test "validates each destination, relays in both directions and ends with the worker", c do
    socket = request(c.route, "1.1.1.1", 443)
    assert_receive {:connect, {1, 1, 1, 1}, 443}
    assert {:ok, peer} = :gen_tcp.accept(c.listener, 5_000)
    assert {:ok, <<5, 0, _::binary>>} = :gen_tcp.recv(socket, 10, 5_000)
    assert :ok = :gen_tcp.send(socket, "out")
    assert {:ok, "out"} = :gen_tcp.recv(peer, 3, 5_000)
    assert :ok = :gen_tcp.send(peer, "in")
    assert {:ok, "in"} = :gen_tcp.recv(socket, 2, 5_000)

    pending = handshake(c.route)
    send(c.owner.pid, :close)
    assert Task.await(c.owner) == :ok

    for live <- [socket, peer, pending],
        do: assert({:error, :closed} = :gen_tcp.recv(live, 0, 5_000))

    assert {:error, _} = :gen_tcp.connect(@local, c.route, @opts, 5_000)
  end

  test "never connects to private addresses, local names or malformed destinations", c do
    for host <- [
          "127.0.0.1",
          "localhost",
          "169.254.169.254",
          "10.2.0.4",
          "192.168.1.1",
          "::1",
          "::ffff:127.0.0.1",
          "printer.local",
          "https://example.org",
          <<0xFF>>
        ] do
      socket = request(c.route, host, 443)
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5_000)
    end

    socket = request(c.route, "1.1.1.1", 0)
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5_000)
    refute_received {:connect, _, _}
    Task.shutdown(c.owner, :brutal_kill)
  end

  test "a stalled or invalid client neither blocks another connection nor survives cancellation",
       c do
    pending = handshake(c.route)
    other = handshake(c.route)
    :ok = :gen_tcp.send(other, <<5, 3, 0, 3, 0>>)
    assert {:error, :closed} = :gen_tcp.recv(other, 0, 5_000)
    Task.shutdown(c.owner, :brutal_kill)
    assert {:error, :closed} = :gen_tcp.recv(pending, 0, 5_000)
    refute_received {:connect, _, _}
  end
end
