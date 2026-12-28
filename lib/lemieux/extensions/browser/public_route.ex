defmodule Lemieux.Extensions.Browser.PublicRoute do
  @moduledoc false

  alias Lemieux.Extensions.Browser.Policy
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.WebFetch.Address

  @socket [:binary, active: false, send_timeout: 5_000, send_timeout_close: true]
  @limit 32
  @timeout 5_000

  # Chromium uses the domain-name form of SOCKS5 CONNECT, even for IPs.
  # Resolve every destination here, including redirects, scripts and sockets,
  # and connect to a checked IP. A preflight lookup followed by DNS in Chrome
  # would leave a second, unchecked resolution. TLS stays end to end.
  @doc "Opens the Chromium worker's loopback listener with a fixed connection budget."
  @spec listen(supervisor :: atom(), connect :: function()) ::
          {:ok, :inet.port_number()} | {:error, term()}
  def listen(supervisor, connect \\ &connect/2) do
    owner = self()
    tasks = Sup.task_supervisor(supervisor)

    with {:ok, listener} <- :gen_tcp.listen(0, [ip: {127, 0, 0, 1}, backlog: @limit] ++ @socket),
         {:ok, port} <- :inet.port(listener),
         {:ok, _} <-
           Task.Supervisor.start_child(tasks, fn ->
             pool(owner, tasks, listener, connect)
           end) do
      {:ok, port}
    end
  end

  # The listener belongs to the browser worker and closes with it. Reap
  # established and partially negotiated connections even on a brutal kill.
  defp pool(owner, tasks, listener, connect) do
    ref = Process.monitor(owner)

    workers =
      for _ <- 1..@limit do
        Task.Supervisor.async(tasks, fn -> accept(listener, connect) end)
      end

    receive do
      {:DOWN, ^ref, :process, ^owner, _} -> Enum.each(workers, &Task.shutdown(&1, :brutal_kill))
    end
  end

  defp accept(listener, connect) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        serve(socket, connect)
        accept(listener, connect)

      {:error, _} ->
        :ok
    end
  end

  defp serve(client, connect) do
    with {:ok, <<5, 1, 0>>} <- :gen_tcp.recv(client, 3, @timeout),
         :ok <- :gen_tcp.send(client, <<5, 0>>),
         {:ok, <<5, 1, 0, 3, length>>} when length > 0 <- :gen_tcp.recv(client, 5, @timeout),
         {:ok, <<host::binary-size(^length), port::16>>} when port > 0 <-
           :gen_tcp.recv(client, length + 2, @timeout),
         true <- Policy.public_host?(host),
         {:ok, [ip | _] = addresses} <- Address.resolve(host),
         :ok <- Address.check(addresses),
         {:ok, peer} <- connect.(ip, port) do
      exchange(client, peer)
    end
  after
    :gen_tcp.close(client)
  end

  defp connect(ip, port) do
    family = if tuple_size(ip) == 8, do: :inet6, else: :inet
    :gen_tcp.connect(ip, port, [family | @socket], @timeout)
  end

  defp exchange(client, peer) do
    with :ok <- :gen_tcp.send(client, <<5, 0, 0, 1, 0, 0, 0, 0, 0, 0>>),
         :ok <- :inet.setopts(client, active: :once),
         :ok <- :inet.setopts(peer, active: :once),
         do: relay(client, peer)
  after
    :gen_tcp.close(peer)
  end

  defp relay(client, peer) do
    receive do
      {:tcp, socket, data} when socket == client or socket == peer ->
        target = if socket == client, do: peer, else: client

        with :ok <- :gen_tcp.send(target, data),
             :ok <- :inet.setopts(socket, active: :once),
             do: relay(client, peer)

      {:tcp_closed, _} ->
        :ok

      {:tcp_error, _, _} ->
        :ok
    end
  end
end
