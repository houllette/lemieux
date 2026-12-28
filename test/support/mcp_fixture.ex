defmodule LemieuxTest.MCPFixture do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Lemieux.MCP.Client
  alias Lemieux.Tool.Result
  alias LemieuxTest.CommandGate

  @fixture Path.expand("../fixtures/mcp_server.py", __DIR__)

  # Let the kernel choose a free loopback port. Folding scheduler-local
  # integers into a small range can assign concurrent servers the same port.
  @spec free_port() :: pos_integer()
  def free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  @doc "Starts the Python HTTP peer. OAuth redirect URIs need the original port on retries."
  @spec serve(mode :: String.t(), port :: pos_integer(), retry :: :same_port | :fresh_port) ::
          pos_integer()
  def serve(mode, port, retry \\ :same_port), do: serve(mode, port, retry, 3)

  defp serve(mode, port, retry, attempts) do
    server =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        :hide,
        line: 1024,
        args: [@fixture, mode, "--http", to_string(port)]
      ])

    # Captured now, not in on_exit: by then the test process that owns the port
    # has finished, the port is closed, and Port.info returns nil — which is
    # how a run leaves a trail of orphaned servers holding their pipes open.
    {:os_pid, os_pid} = Port.info(server, :os_pid)

    on_exit(fn -> System.cmd("kill", ["-9", to_string(os_pid)], stderr_to_stdout: true) end)

    # Require the child's own readiness signal. Between closing our test
    # socket and Python binding it, another test may have taken the port.
    receive do
      {^server, {:data, {:eol, "ready"}}} ->
        port

      {^server, {:exit_status, _status}} when attempts > 1 ->
        next_port = if retry == :fresh_port, do: free_port(), else: port
        serve(mode, next_port, retry, attempts - 1)

      {^server, {:exit_status, status}} ->
        flunk("the fixture exited with status #{status} before listening on #{port}")
    after
      5_000 -> flunk("the fixture never listened on #{port}")
    end
  end

  @spec held_call(client :: pid(), gate :: map(), args :: map()) :: tuple()
  def held_call(client, gate, args \\ %{}) do
    {:ok, port} = :inet.port(gate.listener)
    Client.call_tool(client, "slow", Map.put(args, "control_port", port))
  end

  @doc "Checks that one request completes while a second request is still held on the wire."
  @spec assert_independent(client :: pid(), input :: String.t()) :: tuple()
  def assert_independent(client, input) do
    gate = CommandGate.new()
    slow = Task.async(fn -> held_call(client, gate) end)
    socket = CommandGate.ready(gate)
    fast = Task.async(fn -> Client.call_tool(client, "fast", %{"text" => input}) end)

    expected = "fast: " <> input
    assert {:ok, %Result{model_text: ^expected}} = Task.await(fast)
    assert Task.yield(slow, 0) == nil
    assert :ok = CommandGate.release(socket)
    assert {:ok, %Result{model_text: "released"}} = Task.await(slow)
  end
end
