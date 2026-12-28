defmodule Lemieux.MCP.HTTPTest do
  @moduledoc """
  Driven against the fixture serving real HTTP on a real socket.

  The fixture validates the headers this revision requires and answers `400`
  with a `HeaderMismatch` when they disagree with the body — so these tests
  fail if the transport stops sending them, which is the failure that would
  otherwise show up only against somebody else's server.
  """

  use ExUnit.Case, async: true

  alias Lemieux.MCP.Client
  alias Lemieux.MCP.Transport.HTTP
  alias Lemieux.Tool.Result

  alias LemieuxTest.HTTPFixture
  alias LemieuxTest.MCPFixture

  setup do
    %{port: MCPFixture.free_port()}
  end

  defp start(mode, port, opts \\ []) do
    port = MCPFixture.serve(mode, port, :fresh_port)

    client = [
      server: "fixture",
      transport: {HTTP, %{url: "http://127.0.0.1:#{port}/mcp"}},
      timeout: :timer.seconds(10)
    ]

    start_supervised!({Client, client ++ opts}, id: {:http_client, port})
  end

  describe "a modern server" do
    test "discovers and calls stateless tools with versioned requests", %{port: port} do
      client = start("modern", port)
      info = Client.info(client)

      assert info.era == :modern
      assert info.version == "2026-07-28"
      assert info.ready?, info.failure || ""
      assert info.server_info == %{"name" => "fixture", "version" => "1.0.0"}

      assert {:ok, tools} = Client.list_tools(client)
      assert Enum.any?(tools, &(&1.name == "echo"))

      assert {:ok, %Result{model_text: "echo: over http"}} =
               Client.call_tool(client, "echo", %{"text" => "over http"})
    end
  end

  describe "parameters a server asks to be mirrored into headers" do
    test "are sent as Mcp-Param headers", %{port: port} do
      client = start("modern", port)

      # Listing first is what teaches the transport which arguments to mirror.
      assert {:ok, _tools} = Client.list_tools(client)

      assert {:ok, output} =
               Client.call_tool(client, "routed", %{"region" => "us-west1", "query" => "SELECT 1"})

      assert output.model_text == "region header: us-west1"
    end

    # Required by the specification: one malformed annotation costs one tool,
    # not the whole list.
    test "a tool whose annotations are unusable is left out, and the rest work", %{port: port} do
      assert {:ok, tools} = start("modern", port) |> Client.list_tools()

      refute Enum.any?(tools, &(&1.name == "badly_routed"))
      assert Enum.any?(tools, &(&1.name == "echo"))
      assert Enum.any?(tools, &(&1.name == "routed"))
    end
  end

  describe "an event stream" do
    # A server may answer either way, per request, and a client must cope with
    # both. This one streams a progress notification before the response.
    test "is read past its notifications to the response", %{port: port} do
      client = start("sse", port)

      assert {:ok, %Result{model_text: "echo: streamed"}} =
               Client.call_tool(client, "echo", %{"text" => "streamed"})
    end

    # A changed tool list announced beside an unrelated answer is still a
    # changed tool list.
    test "a list change announced in it is heard, and the tools listed again", %{port: port} do
      client = start("sse", port, notify: self())

      assert {:ok, _tools} = Client.list_tools(client)
      assert {:ok, %Result{model_text: "changed"}} = Client.call_tool(client, "change", %{})

      assert_receive {:mcp_tools_changed, %{client: ^client, tools: tools}}
      assert Enum.any?(tools, &(&1.name == "added"))
    end
  end

  describe "concurrency" do
    test "a fast request completes while another HTTP request is held", %{port: port} do
      MCPFixture.assert_independent(start("duplex", port), "http")
    end

    test "concurrent calls carry the revision headers before listing tools", %{port: port} do
      client = start("modern", port)
      assert Client.info(client).mode == :independent

      tasks =
        for n <- 1..4,
            do: Task.async(fn -> Client.call_tool(client, "echo", %{"text" => "#{n}"}) end)

      answers = Enum.map(tasks, &Task.await(&1, 10_000))

      assert Enum.sort(for {:ok, %Result{model_text: text}} <- answers, do: text) ==
               ["echo: 1", "echo: 2", "echo: 3", "echo: 4"]
    end
  end

  describe "a server from before the stateless rewrite" do
    test "is detected through the body of its 400, and handshaken with", %{port: port} do
      info = start("legacy", port) |> Client.info()

      assert info.era == :legacy
      assert info.version == "2025-11-25"
      assert info.ready?, info.failure || ""
    end

    # The fixture rejects anything after initialize that does not echo the
    # session it minted, so working at all proves the header is carried.
    test "its session id is carried on every later request", %{port: port} do
      client = start("legacy", port)

      assert {:ok, tools} = Client.list_tools(client)
      assert Enum.any?(tools, &(&1.name == "echo"))

      assert {:ok, %Result{model_text: "echo: hi"}} =
               Client.call_tool(client, "echo", %{"text" => "hi"})
    end
  end

  describe "when the server is not there" do
    test "a refused connection is reported rather than crashing the client" do
      client =
        start_supervised!(
          {Client, server: "gone", transport: {HTTP, %{url: "http://127.0.0.1:1/mcp"}}},
          id: :refused
        )

      refute Client.info(client).ready?
      assert {:error, _message} = Client.list_tools(client)
      assert Process.alive?(client)
    end
  end

  describe "transport hardening" do
    test "merge preserves newer token and binding when a stale concurrent call finishes later" do
      {:ok, initial} = HTTP.connect(%{url: "http://127.0.0.1:1/mcp"})

      refreshed = %{
        initial
        | token: "fresh-token",
          binding: %{resource: "https://mcp.example"},
          token_epoch: 2,
          inbox: [%{"method" => "notifications/tools/list_changed"}]
      }

      stale = %{
        initial
        | token: "old-token",
          binding: %{resource: "https://old.example"},
          token_epoch: 1,
          session_id: "sess-1",
          inbox: [%{"method" => "notifications/prompts/list_changed"}]
      }

      merged = initial |> HTTP.merge(refreshed) |> HTTP.merge(stale)

      assert merged.token == "fresh-token"
      assert merged.binding == %{resource: "https://mcp.example"}
      assert merged.token_epoch == 2
      assert merged.session_id == "sess-1"

      assert merged.inbox == [
               %{"method" => "notifications/tools/list_changed"},
               %{"method" => "notifications/prompts/list_changed"}
             ]
    end

    test "lowercases static headers so OAuth tokens replace uppercase Authorization" do
      owner = self()
      body = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "result" => %{"ok" => true}})

      url =
        HTTPFixture.url(fn _path, _headers, _body, _socket, lines ->
          send(owner, {:raw_headers, lines})
          %{status: 200, headers: [], body: body}
        end) <> "/mcp"

      {:ok, state} =
        HTTP.connect(%{
          url: url,
          headers: %{"Authorization" => "Bearer static-old", "X-Custom" => "yes"}
        })

      state = %{state | token: "oauth-fresh", token_epoch: 1}
      request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "params" => %{}}

      assert {:ok, %{"result" => %{"ok" => true}}, _state} = HTTP.call(state, request, 5_000)
      assert_receive {:raw_headers, lines}

      auth_lines =
        Enum.filter(lines, &String.starts_with?(String.downcase(&1), "authorization:"))

      assert [auth_line] = auth_lines
      assert String.downcase(auth_line) == "authorization: bearer oauth-fresh"
      refute Enum.any?(lines, &(&1 =~ "static-old"))
    end

    test "assembles multi-line SSE JSON data frames and flushes trailing events at EOF" do
      sse_body =
        [
          ": keepalive",
          "event: message",
          ~s(data: {"jsonrpc":"2.0",),
          ~s(data: "id":1,),
          ~s(data: "result":{"multi":"line"}}),
          "",
          ~s(data: {"jsonrpc":"2.0",),
          ~s(data: "method":"notifications/tools/list_changed"})
        ]
        |> Enum.join("\r\n")

      url =
        HTTPFixture.url(fn _headers, _body, _socket ->
          %{status: 200, headers: [{"content-type", "text/event-stream"}], body: sse_body}
        end) <> "/mcp"

      {:ok, state} = HTTP.connect(%{url: url})
      request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "params" => %{}}

      assert {:ok, %{"result" => %{"multi" => "line"}}, updated} =
               HTTP.call(state, request, 5_000)

      assert [%{"method" => "notifications/tools/list_changed"}] = updated.inbox
    end

    test "rejects oversized HTTP response bodies instead of buffering unbounded data" do
      owner = self()
      # The client must reject the first 4 KiB before the final byte arrives.
      url =
        HTTPFixture.url(fn _headers, _body, socket ->
          :ok =
            :gen_tcp.send(socket, [
              "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 4097\r\nconnection: close\r\n\r\n",
              String.duplicate("a", 4_096)
            ])

          send(owner, {:waiting_for_rejection, self()})

          receive do
            :finish -> :gen_tcp.send(socket, "a")
          after
            60_000 -> exit(:response_not_rejected)
          end

          :sent
        end) <> "/mcp"

      {:ok, state} = HTTP.connect(%{url: url, max_body_bytes: 1_024})
      request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "params" => %{}}

      assert {:error, reason, _state} = HTTP.call(state, request, 5_000)
      assert reason =~ "exceeded 1024 bytes"
      assert_receive {:waiting_for_rejection, server}
      send(server, :finish)
    end
  end
end
