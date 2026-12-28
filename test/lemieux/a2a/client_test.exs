defmodule Lemieux.A2A.ClientTest do
  use ExUnit.Case, async: true
  alias Lemieux.A2A
  alias Lemieux.A2A.{Card, Error, Handler, JSONRPC, Message, REST, SSE}
  alias Lemieux.A2A.Task, as: A2ATask
  alias Lemieux.Providers.Scripted
  alias Lemieux.Tools.AskUser
  alias LemieuxTest.{A2AFixture, HTTPAgent}

  @moduletag :tmp_dir
  @tenant "red/blue & green"
  @ext "urn:example:verify/v1"
  @hook "https://hooks.example.org/client"

  setup %{tmp_dir: dir} do
    question =
      Scripted.tool_call("ask", "ask_user", %{
        "question" => "Where?",
        "options" => [%{"label" => "here"}, %{"label" => "there"}]
      })

    provider = Scripted.new([question, Scripted.complete("fine"), Scripted.complete("bye")])
    parent = self()

    push = fn
      "alice", @hook -> {:ok, fn _, body -> send(parent, {:push, JSON.decode!(body)}) end}
      _, _ -> :error
    end

    pid =
      A2AFixture.mount(dir, provider,
        tools: [AskUser],
        interfaces: [{:http_json, "https://example.org/base"}],
        tenant: @tenant,
        extensions: [%{"uri" => @ext, "required" => true}],
        extended_card: fn "alice", card -> {:ok, %{card | name: "Private"}} end,
        push_target: push
      )

    opts = [server: pid, principal: "alice"]

    url =
      HTTPAgent.start(fn verb, target, body, headers ->
        send(parent, {:request, verb, target, headers, body})
        serve(verb, target, body, headers, opts)
      end)

    %{url: url <> "/base", provider: provider}
  end

  defp serve("GET", "/.well-known/agent-card.json", _, headers, opts),
    do: REST.discovery(headers, opts)

  defp serve("POST", "/base", body, headers, opts) do
    case Handler.http(body, headers, opts) do
      {200, %{"content-type" => "text/event-stream"} = fields, %{"result" => first, "id" => id}} ->
        {:chunked, fields,
         Stream.map(Handler.responses(first, opts), &SSE.frame(JSONRPC.reply(id, &1)))}

      result ->
        result
    end
  end

  defp serve(verb, "/base" <> target, body, headers, opts) do
    case REST.dispatch(verb, target, body, headers, opts) do
      {200, %{"content-type" => "text/event-stream"} = fields, first} ->
        {:chunked, fields, Stream.map(Handler.responses(first, opts), &SSE.frame/1)}

      result ->
        result
    end
  end

  test "HTTP adapters check authentication and media before executing a request" do
    opts = [principal: "alice"]
    assert {401, _, _} = Handler.http("", [], [])
    assert {401, _, _} = REST.dispatch("POST", "/message:send", "{}", [], [])

    for headers <- [
          [{"Content-Type", "text/plain"}],
          [{"content-type", "application/json"}, {"Content-Type", "text/plain"}]
        ] do
      assert {200, _, %{"error" => %{"code" => -32_005}}} = Handler.http("", headers, opts)

      assert {400, _, %{"error" => %{"details" => [%{"reason" => "CONTENT_TYPE_NOT_SUPPORTED"}]}}} =
               REST.dispatch("POST", "/message:send", "{}", headers, opts)
    end

    assert {200, _, %{"error" => %{"code" => -32_700}}} =
             Handler.http("{", [{"Content-Type", "Application/JSON; charset=utf-8"}], opts)
  end

  for binding <- [:jsonrpc, :http_json] do
    @binding binding
    test "#{binding} reports the confirmed subset once per unary or streaming request", %{
      url: url
    } do
      owner = self()
      notify = fn uris -> send(owner, {:confirmed, uris}) end

      opts = [
        binding: @binding,
        extensions: ["urn:other", @ext, @ext],
        tenant: @tenant,
        on_extensions: notify
      ]

      assert {:ok, %Card{}} = A2A.card(url, opts)
      assert_received {:request, "GET", "/.well-known/agent-card.json", _, _}
      assert {:error, _} = A2A.task(url, "missing", opts)
      assert_received {:request, _, _, _, _}
      refute_received {:confirmed, _}
      assert {:ok, %Card{}} = A2A.extended_card(url, opts)
      assert_received {:request, _, _, %{"a2a-extensions" => "urn:other," <> @ext}, _}
      assert_received {:confirmed, [@ext]}
      refute_received {:confirmed, _}

      assert {:ok, %{state: :input_required}} = A2A.ask(url, "ask", [stream: self()] ++ opts)
      assert_received {:confirmed, [@ext]}
      refute_received {:confirmed, _}
    end

    test "#{binding} routes the full lifecycle and every optional operation", %{url: url} do
      opts = [
        binding: @binding,
        auth: {:bearer, "client-secret"},
        extensions: [@ext],
        tenant: @tenant,
        error_format: :structured
      ]

      assert {:ok, %Card{name: "Private"}} = A2A.extended_card(url, opts)
      assert_receive {:request, _, _, headers, _}
      assert headers["authorization"] == "Bearer client-secret"
      assert headers["a2a-extensions"] == @ext
      assert headers["a2a-version"] == "1.0"
      config = %{"url" => @hook, "id" => "status:1#x+c"}

      assert {:ok, task} =
               A2A.ask(
                 url,
                 "ask",
                 [
                   history_length: 0,
                   accepted_output_modes: ["text/plain"],
                   metadata: %{"trace" => "test"}
                 ] ++ opts
               )

      assert task.state == :input_required
      assert task.history == []
      watcher = self()
      id = task.id
      subscription = Task.async(fn -> A2A.subscribe(url, id, [stream: watcher] ++ opts) end)
      assert_receive {:a2a, ^id, {:status, %{state: :input_required}}}
      assert {:ok, %{history: [_]}} = A2A.task(url, task.id, [history_length: 1] ++ opts)

      assert {:ok, %{"tasks" => [found]}} =
               A2A.list(url, %{"contextId" => task.context_id, "includeArtifacts" => false}, opts)

      assert found["id"] == task.id
      refute Map.has_key?(found, "artifacts")

      assert {:ok, %{"tasks" => []}} = A2A.list(url, %{"contextId" => "unrelated"}, opts)

      assert {:ok, saved} = A2A.create_push_config(url, task.id, config, opts)

      assert_receive {:push,
                      %{
                        "task" => %{
                          "id" => ^id,
                          "status" => %{"state" => "TASK_STATE_INPUT_REQUIRED"}
                        }
                      }}

      assert {:ok, ^saved} = A2A.push_config(url, task.id, config["id"], opts)

      assert {:ok, %{"configs" => [^saved]}} =
               A2A.list_push_configs(url, task.id, %{"pageSize" => 1}, opts)

      assert A2A.delete_push_config(url, task.id, config["id"], opts) == {:ok, %{}}
      assert {:ok, %{"configs" => []}} = A2A.list_push_configs(url, task.id, %{}, opts)

      assert {:ok, %{state: :canceled}} =
               A2A.cancel(url, task.id, [metadata: %{"reason" => "test"}] ++ opts)

      assert {:ok, %{id: ^id, state: :canceled}} = Task.await(subscription)
      assert_receive {:a2a, ^id, {:status, %{state: :canceled}}}
      refute_receive {:push, _}, 20

      assert {:ok, completed} =
               A2A.ask(url, "again", [stream: self(), push_config: config] ++ opts)

      assert completed.state == :completed
      assert A2ATask.text(completed) == "fine"

      assert {:ok, %{"tasks" => [with_artifacts]}} =
               A2A.list(
                 url,
                 %{"contextId" => completed.context_id, "includeArtifacts" => true},
                 opts
               )

      assert with_artifacts["id"] == completed.id
      assert [%{"parts" => [%{"text" => "fine"}]}] = with_artifacts["artifacts"]

      assert_receive {:push, %{"task" => %{"status" => %{"state" => "TASK_STATE_COMPLETED"}}}}
      assert_receive {:a2a, _, {:delta, "fine"}}
      assert {:error, %Error{} = error} = A2A.subscribe(url, task.id, opts)
      assert error.reason == "UNSUPPORTED_OPERATION"
      refute inspect(error) =~ "client-secret"
    end
  end

  test "confirmation ignores unsolicited and repeated URIs and tolerates peers that omit the header" do
    owner = self()
    notify = fn uris -> send(owner, {:confirmed, uris}) end
    opts = [extensions: [@ext], on_extensions: notify]

    for {fields, expected} <- [
          {%{"a2a-extensions" => "urn:unrequested, #{@ext}, #{@ext}"}, [@ext]},
          {%{}, []}
        ] do
      url =
        HTTPAgent.start(fn _, body ->
          id = JSON.decode!(body)["id"]
          {200, fields, JSONRPC.reply(id, %{"message" => Message.agent("hello")})}
        end)

      assert {:ok, %{"role" => "ROLE_AGENT"}} = A2A.ask(url, "go", opts)
      assert_received {:confirmed, ^expected}
      refute_received {:confirmed, _}
    end
  end

  test "a success header does not confirm a mismatched task response" do
    url =
      HTTPAgent.start(fn _, body ->
        id = JSON.decode!(body)["id"]
        wrong = %{"id" => "other", "status" => %{"state" => "TASK_STATE_COMPLETED"}}
        {200, %{"a2a-extensions" => @ext}, JSONRPC.reply(id, wrong)}
      end)

    opts = [extensions: [@ext], on_extensions: fn _ -> flunk("unverified response") end]
    assert {:error, reason} = A2A.task(url, "expected", opts)
    assert reason =~ "identity"
  end

  test "the standard client refuses to send secrets to a nonlocal plaintext endpoint" do
    url = "http://example.invalid"
    opts = [error_format: :structured]

    for options <- [
          [auth: {:bearer, "fixture"}],
          [headers: [{"x-api-key", "fixture"}]],
          [push_config: %{"url" => @hook, "token" => "fixture"}]
        ] do
      assert {:error, %Error{kind: :invalid_request}} = A2A.ask(url, "go", opts ++ options)
    end

    assert {:error, %Error{kind: :invalid_request}} =
             A2A.create_push_config(url, "task", %{"url" => @hook, "token" => "fixture"}, opts)
  end

  test "negotiating does not forward credentials or follow card URLs", %{
    url: url,
    provider: provider
  } do
    assert {:ok, %Card{}, "https://example.org/base", opts} =
             A2A.negotiate(url, extensions: [@ext], auth: {:bearer, "fixture"})

    refute Keyword.has_key?(opts, :auth)
    assert opts[:binding] == :http_json
    assert opts[:tenant] == @tenant
    assert {:ok, %{state: :input_required}} = A2A.ask(url, "work", opts)
    assert length(Scripted.requests(provider)) == 1
  end

  test "no request leaves for a capability or version known to be unavailable", %{url: url} do
    for opts <- [
          [capabilities: %{}, stream: self()],
          [version: "2.0"],
          [binding: :unknown],
          [extensions: ["bad\r\n"]],
          [on_extensions: :invalid]
        ] do
      assert {:error, %Error{kind: :invalid_request}} =
               A2A.ask(url, "work", [error_format: :structured] ++ opts)
    end

    assert {:error, _} = A2A.extended_card(url, capabilities: %{})
    assert {:error, _} = A2A.create_push_config(url, "a", %{"url" => @hook}, capabilities: %{})
    refute_receive {:request, _, _, _, _}, 20
  end

  test "tenant and TLS policy cannot be overridden by request data", %{url: url} do
    for opts <- [[], [tenant: "pinned"]] do
      assert {:error, %Error{kind: :invalid_request}} =
               A2A.list(url, %{"tenant" => "injected"}, [error_format: :structured] ++ opts)
    end

    for {address, tls} <- [
          {url, [certfile: "/private"]},
          {"https://example.org", [verify: :verify_none]},
          {"https://example.org", [server_name_indication: :disable]}
        ] do
      assert {:error, %Error{kind: :invalid_request}} =
               A2A.card(address, tls: tls, error_format: :structured)
    end

    refute_receive {:request, _, _, _, _}, 20
  end

  test "REST errors retain recognized A2A reasons without trusting messages or domains", %{
    url: url
  } do
    opts = [binding: :http_json, extensions: [@ext], tenant: @tenant, error_format: :structured]

    assert {:error, %Error{kind: :http, status: 404, reason: "TASK_NOT_FOUND"}} =
             A2A.task(url, "x:cancel/a", opts)

    assert_receive {:request, "GET", "/base/red%2Fblue%20%26%20green/tasks/x%3Acancel%2Fa", _, ""}

    assert {:error, %Error{reason: "EXTENSION_SUPPORT_REQUIRED"}} =
             A2A.list(url, %{}, Keyword.delete(opts, :extensions))

    fake =
      HTTPAgent.start(fn _, _ ->
        {400,
         %{
           "error" => %{
             "message" => "reflected secret",
             "details" => [
               %{
                 "@type" => "type.googleapis.com/google.rpc.ErrorInfo",
                 "reason" => "TASK_NOT_FOUND",
                 "domain" => "example.org"
               }
             ]
           }
         }}
      end)

    assert {:error, %Error{kind: :http, status: 400, reason: nil} = error} =
             A2A.task(fake, "x", opts)

    refute inspect(error) =~ "reflected secret"
  end

  test "a second stream identity or a frame after a direct reply is rejected" do
    first = %{
      "task" => %{"id" => "t", "contextId" => "c", "status" => %{"state" => "TASK_STATE_WORKING"}}
    }

    last = %{
      "task" => %{
        "id" => "other",
        "contextId" => "c",
        "status" => %{"state" => "TASK_STATE_COMPLETED"}
      }
    }

    for event <- [first, %{"message" => Message.agent("direct")}] do
      url =
        HTTPAgent.start(fn _, _ ->
          {200, "text/event-stream", [SSE.frame(event), SSE.frame(last)], 0}
        end)

      assert {:error, %Error{kind: :invalid_response}} =
               A2A.ask(url, "hi", binding: :http_json, stream: self(), error_format: :structured)
    end
  end
end
