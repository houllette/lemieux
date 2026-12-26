defmodule Lemieux.MCP.TransportLifecycleTest do
  use ExUnit.Case, async: true

  alias Lemieux.MCP.Client

  # The same peer across all three transport modes. Duplex replies are injected
  # as whole frames so a change during a list operation needs no timed sleeps.
  defmodule Peer do
    @behaviour Lemieux.MCP.Transport

    @impl true
    def configure(config, _opts), do: {:ok, config}
    @impl true
    def connect(config), do: {:ok, config}
    @impl true
    def mode(state), do: state.mode
    @impl true
    def close(_state), do: :ok
    @impl true
    def prepare_tools(state, tools), do: {tools, state}

    @impl true
    def call(state, %{"method" => "server/discover", "id" => id}, _) do
      versions = %{"supportedVersions" => ["2026-07-28"]}
      {:ok, %{"jsonrpc" => "2.0", "id" => id, "result" => versions}, state}
    end

    def call(state, %{"method" => "prompts/list"}, _), do: {:error, {:needs_auth, %{}}, state}
    def call(_state, %{"method" => "resources/list"}, _), do: exit(:epipe)

    def call(state, %{"method" => "tools/list", "id" => id}, _) do
      send(state.owner, {:listing, self(), id})

      receive do
        :finish -> {:ok, %{"id" => id, "result" => %{"tools" => []}}, state}
      after
        60_000 -> {:error, :expired, state}
      end
    end

    @impl true
    def notify(state, %{"method" => "prompts/list"}), do: {:error, :closed, state}

    def notify(state, frame) do
      send(state.owner, {:wire, frame})
      {:ok, state}
    end

    @impl true
    def handle_message(state, {:frames, frames}), do: {:ok, frames, state}
    def handle_message(_state, _message), do: :unknown
  end

  defp client(mode) do
    pid =
      start_supervised!(
        {Client, server: "peer", notify: self(), transport: {Peer, %{mode: mode, owner: self()}}}
      )

    assert :ok = Client.finish_startup(pid)
    pid
  end

  test "a serial transport surfaces request exits and authentication separately" do
    server = client(:serial)
    assert {:error, "needs authorization"} = Client.list_prompts(server)
    assert {:error, "the MCP server peer stopped: :epipe"} = Client.list_resources(server)
    assert Client.info(server).era == :modern
  end

  test "an independent caller's departure cancels its worker and only its own wire request" do
    server = client(:independent)
    caller = Task.async(fn -> Client.list_tools(server) end)
    assert_receive {:listing, worker, id}
    monitor = LemieuxTest.Sync.monitor(worker)
    other = Task.async(fn -> Client.list_tools(server) end)
    assert_receive {:listing, kept, other_id}
    refute other_id == id
    Task.shutdown(caller, :brutal_kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}

    assert_receive {:wire,
                    %{"method" => "notifications/cancelled", "params" => %{"requestId" => ^id}}}

    send(kept, :finish)
    assert Task.await(other) == {:ok, []}
    assert {:error, "needs authorization"} = Client.list_prompts(server)
    assert {:error, message} = Client.list_resources(server)
    assert message =~ "epipe"
  end

  test "a killed independent request is reported without stranding the next one" do
    server = client(:independent)
    caller = Task.async(fn -> Client.list_tools(server) end)
    assert_receive {:listing, worker, _}
    Process.exit(worker, :kill)
    assert {:error, message} = Task.await(caller)
    assert message =~ "peer failed: :killed"
    assert {:error, "needs authorization"} = Client.list_prompts(server)
  end

  test "a duplex peer can change lists, but cannot ask the host to run arbitrary methods" do
    server = client(:duplex)
    assert {:error, ":closed"} = Client.list_prompts(server)
    send(server, :unrelated)

    send(
      server,
      {:frames,
       [
         %{"method" => "notifications/prompts/list_changed"},
         %{"method" => "notifications/resources/list_changed"},
         %{"method" => "notifications/progress", "params" => %{"progressToken" => "late"}},
         %{"method" => "notifications/message", "params" => %{"data" => "diagnostic"}},
         %{"id" => 123, "method" => "unsupported"}
       ]}
    )

    for kind <- [:prompts, :resources] do
      assert_receive {:mcp_list_changed, %{kind: ^kind, server: "peer", client: ^server}}
    end

    assert_receive {:wire, %{"id" => 123, "error" => %{"code" => -32_601, "message" => text}}}
    assert text =~ "unsupported"
  end

  test "a burst of changes during a failed listing earns exactly one follow-up refresh" do
    server = client(:duplex)
    change = %{"method" => "notifications/tools/list_changed"}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(server, {:frames, [change, change, change]})
        assert_receive {:wire, %{"id" => first, "method" => "tools/list"}}

        send(
          server,
          {:frames, [%{"id" => first, "error" => %{"code" => -32_603, "message" => "offline"}}]}
        )

        assert_receive {:wire, %{"id" => second, "method" => "tools/list"}}
        refute first == second
        send(server, {:frames, [%{"id" => second, "result" => %{"tools" => []}}]})
        assert_receive {:mcp_tools_changed, %{client: ^server, tools: []}}
        assert Client.info(server).era == :modern
        refute_received {:wire, %{"method" => "tools/list"}}
      end)

    assert log =~ "could not list the changed tools of peer: offline"
  end
end
