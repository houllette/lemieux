defmodule Lemieux.MCP.InspectionTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias LemieuxTest.CommandGate
  alias LemieuxTest.MCPFixture
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir

  defmodule Catalog do
    @moduledoc false
    @behaviour Lemieux.MCP.Transport
    @impl true
    def configure(config, _opts), do: {:ok, config}
    @impl true
    def connect(config), do: {:ok, config}
    @impl true
    def call(state, %{"id" => id, "method" => "server/discover"}, _timeout),
      do:
        {:ok,
         %{
           "id" => id,
           "result" => %{
             "supportedVersions" => ["2026-07-28"],
             "capabilities" => %{"prompts" => %{}}
           }
         }, state}

    def call(%{"name" => "empty"} = state, %{"id" => id, "method" => "tools/list"}, _timeout),
      do: {:ok, %{"id" => id, "result" => %{"tools" => []}}, state}

    def call(state, %{"id" => id, "method" => "tools/list"}, _timeout) do
      tool = %{
        "name" => "files.read",
        "description" => "Read a file",
        "inputSchema" => %{
          "type" => "object",
          "required" => ["path"],
          "properties" => %{"path" => %{"type" => "string"}}
        }
      }

      {:ok, %{"id" => id, "result" => %{"tools" => [tool]}}, state}
    end

    def call(_state, request, _timeout), do: raise("inspection invoked #{inspect(request)}")
    @impl true
    def notify(state, _message), do: {:ok, state}
    @impl true
    def prepare_tools(state, tools), do: {tools, state}
    @impl true
    def close(_state), do: :ok
  end

  setup {SessionFixtures, :runtime}

  defp stdio_session(context, mode, subscriber) do
    fixture = Path.expand("../../fixtures/mcp_server.py", __DIR__)

    {session, _provider} =
      SessionFixtures.start_session(context, [],
        tools: [],
        subscriber: subscriber,
        mcp_servers: [%{"name" => "stdio", "command" => "python3", "args" => [fixture, mode]}]
      )

    session
  end

  test "inspection surfaces a live stdio request while the session remains responsive", context do
    session = stdio_session(context, "duplex", nil)

    assert [%{name: "stdio"}] = Session.mcp_status(session, :infinity)
    [%{client: client}] = Session.mcp_clients(session)
    gate = CommandGate.new()
    task = Task.async(fn -> MCPFixture.held_call(client, gate) end)
    socket = CommandGate.ready(gate)

    assert {:ok, %{stdio: %{pending_count: 1, pending: [pending]}}} =
             Session.inspect_mcp(session, "stdio")

    assert %{tool?: true, progress_count: 0, timeout_ms: 600_000, request_id: id} = pending
    assert :ok = CommandGate.release(socket)
    assert {:ok, %{model_text: "released"}} = Task.await(task)

    assert {:ok,
            %{stdio: %{pending_count: 0, recent: [%{phase: :response, request_id: ^id} | _]}}} =
             Session.inspect_mcp(session, "stdio")
  end

  test "transport closure is visible without discarding cached tool details", context do
    capture_log(fn ->
      session = stdio_session(context, "modern", self())

      Session.mcp_status(session, :infinity)
      [%{client: client}] = Session.mcp_clients(session)
      assert {:ok, %{tools: available}} = Session.inspect_mcp(session, "stdio")

      assert Enum.find(available, &(&1.name == "echo")).input_schema["properties"]["text"]["type"] ==
               "string"

      transport = :sys.get_state(client).transport
      capture = transport.diagnostics
      Port.close(transport.port)
      assert_receive {:lemieux, _, {:mcp_server, %{name: "stdio", status: :failed}}}

      assert {:ok, %{server: %{status: :failed, tool_count: 0}, tools: cached}} =
               Session.inspect_mcp(session, "stdio")

      assert Map.new(cached, &{&1.name, &1.input_schema}) ==
               Map.new(available, &{&1.name, &1.input_schema})

      for tool <- cached do
        assert tool.enabled? == false
        assert tool.reason == "server is failed"
      end

      assert [] = Session.catalog(session)
      refute Process.alive?(capture)
    end)
  end

  test "inspection isolates servers, names tools exactly and includes disabled schemas",
       context do
    capture_log(fn ->
      {session, provider} =
        SessionFixtures.start_session(context, [],
          tools: [],
          subscriber: nil,
          mcp_servers:
            for(name <- ["one", "two", "empty"], do: %{"name" => name, "transport" => "catalog"}),
          mcp_transports: %{"catalog" => Catalog}
        )

      Session.mcp_status(session, :infinity)

      assert {:ok, %{tools: [tool], server: %{name: "one", status: :connected}}} =
               Session.inspect_mcp(session, "one")

      assert tool.name == "files.read"
      assert tool.model_name in Enum.map(Session.catalog(session), &Lemieux.Tool.name/1)
      assert tool.input_schema["required"] == ["path"]
      assert tool.input_schema["properties"]["path"]["type"] == "string"
      assert tool.enabled?
      assert {:ok, [_]} = Session.disable_tools(session, [tool.model_name])

      assert {:ok, %{tools: [%{enabled?: false, reason: "disabled for this session"} = disabled]}} =
               Session.inspect_mcp(session, "one")

      assert disabled.name == tool.name
      assert disabled.input_schema == tool.input_schema

      assert {:ok, %{tools: [], server: %{status: :connected}}} =
               Session.inspect_mcp(session, "empty")

      assert :ok = Session.set_mcp_enabled(session, "two", false)

      assert {:ok, %{tools: [], server: %{status: :disabled}}} =
               Session.inspect_mcp(session, "two")

      assert {:error, :unknown_server} = Session.inspect_mcp(session, "missing")
      assert Scripted.requests(provider) == []
    end)
  end
end
