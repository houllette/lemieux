defmodule Lemieux.A2A.CapabilitiesTest do
  use ExUnit.Case, async: true

  alias Lemieux.A2A.{Card, GRPC, Handler, JSONRPC, Message, Push, REST, Server}
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias LemieuxTest.A2AFixture

  @moduletag :tmp_dir
  @target "https://hooks.example.org/v1"
  @ext "urn:example:citations:1"
  @create :create_task_push_notification_config
  @get :get_task_push_notification_config
  @list :list_task_push_notification_configs
  @delete :delete_task_push_notification_config
  @config %{
    "url" => @target,
    "id" => "notify",
    "token" => "test-only-token",
    "authentication" => %{"scheme" => "Bearer", "credentials" => "test-only-credential"}
  }

  defp mount(dir, extra, script \\ [Scripted.complete("answer")]) do
    opts = [
      store: JSONL.new(Path.join(dir, "private")),
      task_directory: Path.join(dir, "journal")
    ]

    pid = A2AFixture.mount(dir, Scripted.new(script), Keyword.merge(opts, extra))
    [server: pid, principal: "alice", version: "1.0"]
  end

  defp call(opts, method, params) do
    JSONRPC.request(method, params, "req") |> JSONRPC.encode() |> Handler.dispatch(opts)
  end

  defp targets(receiver) do
    fn
      "alice", @target ->
        {:ok, fn headers, body -> send(receiver, {:delivered, headers, JSON.decode!(body)}) end}

      _, _ ->
        :error
    end
  end

  test "service parameters require a matching tenant and declared extensions before admission", %{
    tmp_dir: dir
  } do
    opts =
      mount(dir,
        tenant: "blue",
        interfaces: [{:jsonrpc, "https://example.org"}],
        extensions: [%{"uri" => @ext, "required" => true}],
        streaming: false
      )

    assert {:ok, card} = Server.card(opts)
    wire = Card.to_json(card)
    assert hd(wire["supportedInterfaces"])["tenant"] == "blue"
    assert wire["capabilities"]["streaming"] == false
    assert wire["capabilities"]["extensions"] == [%{"uri" => @ext, "required" => true}]
    params = %{"tenant" => "blue", "message" => Message.new("go")}
    assert call(opts, :send_message, params)["error"]["code"] == -32_008

    service =
      Handler.service_options(
        [{"a2a-VERSION", "1.0.1"}, {"A2A-Extensions", "urn:unused, " <> @ext}],
        opts
      )

    assert service[:extensions] == ["urn:unused", @ext]
    assert service[:version] == "1.0.1"
    assert call(service, :send_message, Map.delete(params, "tenant"))["error"]["code"] == -32_602
    assert call(service, :send_message, %{params | "tenant" => "red"})["error"]["code"] == -32_602
    body = JSONRPC.request(:send_streaming_message, params, "s") |> JSONRPC.encode()
    assert Handler.open_stream(body, service)["error"]["code"] == -32_004
    assert :sys.get_state(opts[:server]).admitted == 0

    assert call(service, :send_message, params)["result"]["task"]["status"]["state"] ==
             "TASK_STATE_COMPLETED"
  end

  test "the response and message handler agree on active extensions, once in declaration order",
       %{tmp_dir: dir} do
    parent = self()
    second = "urn:example:notes:1"

    opts =
      mount(dir,
        extensions: [%{"uri" => @ext}, %{"uri" => second}, %{"uri" => "urn:inactive"}],
        prepare_message: fn _, context ->
          send(parent, {:active, context.extensions})
          {:prompt, "go"}
        end
      )

    fields = [
      {"a2a-version", "1.0"},
      {"A2A-Extensions", " #{second}, ,urn:unrecognized, "},
      {"a2a-extensions", "#{@ext}, #{second}"}
    ]

    assert Handler.service_options(fields)[:extensions] == [second, "urn:unrecognized", @ext]
    params = %{"message" => Message.new("go")}
    body = JSONRPC.request(:send_message, params, 1) |> JSONRPC.encode()
    assert {200, headers, %{"result" => %{"task" => task}}} = Handler.http(body, fields, opts)
    assert_receive {:active, [@ext, ^second]}
    assert headers["a2a-extensions"] == "#{@ext}, #{second}"
    assert task["status"]["state"] == "TASK_STATE_COMPLETED"

    # A retry is a new negotiation even when it reads an existing result.
    retry = [{"a2a-version", "1.0"}, {"a2a-extensions", second}]

    assert {200, headers, %{"task" => ^task}} =
             REST.dispatch("POST", "/message:send", JSON.encode!(params), retry, opts)

    assert headers["a2a-extensions"] == second
    assert :sys.get_state(opts[:server]).admitted == 8

    assert {:error, "InvalidParams", _} =
             Server.request(:list_tasks, %{}, Keyword.put(opts, :extensions, :invalid))

    assert {:ok, %{"totalSize" => 1}} = Server.list_tasks(%{}, opts)
  end

  test "stream headers acknowledge activation without changing frames, errors or public discovery",
       %{tmp_dir: dir} do
    opts =
      mount(dir,
        extensions: [%{"uri" => @ext, "required" => true}],
        prepare_message: fn _, _ -> {:message, Message.agent("direct")} end
      )

    params = %{"message" => Message.new("hello")}
    body = JSONRPC.request(:send_streaming_message, params, 2) |> JSONRPC.encode()
    fields = %{"a2a-version" => "1.0", "a2a-extensions" => @ext}

    assert {200, headers, %{"result" => first}} = Handler.http(body, fields, opts)
    assert headers == %{"content-type" => "text/event-stream", "a2a-extensions" => @ext}
    assert [%{"message" => reply}] = Enum.to_list(Handler.responses(first, opts))
    assert Message.text(reply) == "direct"

    assert {200, ^headers, ^first} =
             REST.dispatch("POST", "/message:stream", JSON.encode!(params), fields, opts)

    assert {200, error_headers, %{"error" => %{"code" => -32_008}}} =
             Handler.http(body, %{fields | "a2a-extensions" => "urn:other"}, opts)

    refute Map.has_key?(error_headers, "a2a-extensions")
    assert {404, missing, _} = REST.dispatch("GET", "/tasks/missing", nil, fields, opts)
    refute Map.has_key?(missing, "a2a-extensions")
    assert {200, public, _} = REST.discovery(fields, opts)
    refute Map.has_key?(public, "a2a-extensions")
  end

  test "gRPC exposes initial metadata on request and preserves the default return shape", %{
    tmp_dir: dir
  } do
    opts = mount(dir, extensions: [%{"uri" => @ext}])
    fields = %{"a2a-version" => "1.0", "a2a-extensions" => "urn:other, #{@ext}"}
    assert {:ok, page} = GRPC.dispatch("ListTasks", %{}, fields, opts)
    opts = Keyword.put(opts, :return_metadata, true)

    assert {:ok, ^page, %{"a2a-extensions" => @ext} = metadata} =
             GRPC.dispatch("ListTasks", %{}, fields, opts)

    assert {:ok, bytes, ^metadata} = GRPC.handle("ListTasks", "", fields, opts)
    assert {:ok, ^page} = GRPC.decode(:list_tasks, :output, bytes)

    assert {:ok, ^page, empty} =
             GRPC.dispatch("ListTasks", %{}, %{fields | "a2a-extensions" => "urn:other"}, opts)

    assert empty == %{}
    assert {:error, %{"code" => 5}} = GRPC.dispatch("GetTask", %{"id" => "x"}, fields, opts)
  end

  test "extended card is resolved only for the authenticated caller", %{tmp_dir: dir} do
    opts =
      mount(dir,
        extended_card: fn
          "alice", card -> {:ok, %{card | description: "Private guidance"}}
          _, _ -> :error
        end
      )

    assert {:ok, card} = Server.card(opts)
    assert card.capabilities.extended_agent_card
    refute card.description == "Private guidance"

    assert call(opts, :get_extended_agent_card, %{})["result"]["description"] ==
             "Private guidance"

    assert call(Keyword.put(opts, :principal, "bob"), :get_extended_agent_card, %{})["error"][
             "code"
           ] == -32_007

    assert call(Keyword.delete(opts, :principal), :get_extended_agent_card, %{})["error"]["code"] ==
             -32_600
  end

  test "push CRUD is task scoped, paged and idempotent, and never returns credentials", %{
    tmp_dir: dir
  } do
    opts = mount(dir, push_target: targets(self()))
    assert {:ok, card} = Server.card(opts)
    assert card.capabilities.push_notifications
    id = call(opts, :send_message, %{"message" => Message.new("go")})["result"]["task"]["id"]
    params = %{"taskId" => id, "id" => "notify"}
    config = Map.put(@config, "taskId", id)
    assert %{"result" => public} = call(opts, @create, config)
    assert public["url"] == @target
    assert public["authentication"] == %{"scheme" => "Bearer"}
    refute Map.has_key?(public, "token")
    assert call(opts, @get, params)["result"] == public

    assert %{"result" => %{"id" => generated_id} = generated} =
             call(opts, @create, Map.delete(config, "id"))

    assert is_binary(generated_id) and generated_id not in ["", "notify"]

    for op <- [@get, @list, @delete, @create] do
      assert call(Keyword.put(opts, :principal, "bob"), op, config)["error"]["code"] == -32_001
    end

    list = %{"taskId" => id, "pageSize" => 1}
    assert %{"configs" => [one], "nextPageToken" => token} = call(opts, @list, list)["result"]
    assert token != ""

    assert %{"configs" => [two], "nextPageToken" => ""} =
             call(opts, @list, Map.put(list, "pageToken", token))["result"]

    assert Enum.sort([one["id"], two["id"]]) == Enum.sort(["notify", generated_id])
    assert call(opts, @delete, params)["result"] == %{}
    assert call(opts, @delete, params)["result"] == %{}
    assert call(opts, @get, params)["error"]["code"] == -32_001
    assert call(opts, @get, %{params | "id" => generated_id})["result"] == generated
    refute File.read!(Path.join(dir, "journal/tasks.json")) =~ "test-only"
  end

  test "inline push delivers authenticated snapshots and rejects forged callbacks", %{
    tmp_dir: dir
  } do
    opts = mount(dir, push_target: targets(self()))

    params = %{
      "message" => Message.new("go"),
      "configuration" => %{"taskPushNotificationConfig" => @config}
    }

    assert %{"result" => %{"task" => %{"id" => id}}} = call(opts, :send_message, params)

    assert_receive {:delivered, headers,
                    %{"task" => %{"id" => ^id, "status" => %{"state" => "TASK_STATE_WORKING"}}}}

    assert headers["authorization"] == "Bearer test-only-credential"
    assert headers["x-a2a-notification-token"] == "test-only-token"
    assert headers["content-type"] == "application/a2a+json"

    assert_receive {:delivered, ^headers,
                    %{"task" => %{"id" => ^id, "status" => %{"state" => "TASK_STATE_COMPLETED"}}} =
                      payload}

    config = Map.put(@config, "taskId", id)
    assert {:ok, ^payload} = Push.verify(config, headers, payload)
    assert {:error, _} = Push.verify(config, %{}, payload)

    for bad_headers <- [
          Map.delete(headers, "x-a2a-notification-token"),
          Map.put(headers, "x-a2a-notification-token", "wrong-only-token"),
          Map.delete(headers, "authorization")
        ] do
      assert {:error, _} = Push.verify(config, bad_headers, payload)
    end

    assert {:error, _} =
             Push.verify(config, headers, Map.put(payload, "message", Message.agent("bad")))

    assert {:error, _} = Push.verify(%{config | "taskId" => "wrong"}, headers, payload)
    refute File.read!(Path.join(dir, "journal/tasks.json")) =~ "test-only"
  end

  test "a rejected task sends its snapshot and a retry without an explicit config id reuses the registration",
       %{tmp_dir: dir} do
    opts =
      mount(dir,
        push_target: targets(self()),
        prepare_message: fn _, _ -> {:reject, "no work"} end
      )

    config = @config |> Map.delete("id") |> Map.put("token", String.duplicate("x", 700))

    params = %{
      "message" => Message.new("go"),
      "configuration" => %{"taskPushNotificationConfig" => config}
    }

    assert %{"result" => %{"task" => %{"id" => id} = task}} = call(opts, :send_message, params)
    assert_receive {:delivered, headers, %{"task" => ^task} = event}
    assert headers["x-a2a-notification-token"] == config["token"]
    assert {:ok, ^event} = Push.verify(Map.put(config, "taskId", id), headers, event)
    assert %{"result" => %{"task" => ^task}} = call(opts, :send_message, params)

    assert %{"result" => %{"configs" => [%{"taskId" => ^id}]}} =
             call(opts, @list, %{"taskId" => id})

    refute File.read!(Path.join(dir, "journal/tasks.json")) =~ config["token"]
  end

  test "registering a webhook after completion delivers the current task", %{tmp_dir: dir} do
    opts = mount(dir, push_target: targets(self()))

    assert %{"result" => %{"task" => %{"id" => id} = task}} =
             call(opts, :send_message, %{"message" => Message.new("go")})

    config = @config |> Map.delete("authentication") |> Map.put("taskId", id)
    assert %{"result" => %{"taskId" => ^id}} = call(opts, @create, config)
    assert_receive {:delivered, headers, %{"task" => ^task} = payload}
    assert headers["x-a2a-notification-token"] == "test-only-token"
    refute Map.has_key?(headers, "authorization")
    assert {:ok, ^payload} = Push.verify(config, headers, payload)

    assert {:error, _} =
             Push.verify(config, Map.delete(headers, "x-a2a-notification-token"), payload)
  end

  test "a blocked delivery stops on config deletion and on owner exit", %{tmp_dir: dir} do
    owner = self()

    target = fn _, _ ->
      {:ok,
       fn _, _ ->
         send(owner, {:posting, self()})
         Process.sleep(:timer.minutes(1))
       end}
    end

    prepare = fn _, _ -> {:auth_required, "Approve", {:prompt, "go"}} end
    opts = mount(dir, push_target: target, prepare_message: prepare)

    params = %{
      "message" => Message.new("go"),
      "configuration" => %{"taskPushNotificationConfig" => @config}
    }

    assert %{"result" => %{"task" => %{"id" => id}}} = call(opts, :send_message, params)
    assert_receive {:posting, pid}
    ref = Process.monitor(pid)
    assert %{"result" => %{}} = call(opts, @delete, %{"taskId" => id, "id" => "notify"})
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert %{"result" => _} = call(opts, @create, Map.put(@config, "taskId", id))
    assert_receive {:posting, pid}
    ref = Process.monitor(pid)
    stop_supervised!(Server)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
  end

  test "a failed host decision cannot crash the shared task server or leak diagnostics", %{
    tmp_dir: dir
  } do
    opts =
      mount(dir,
        extended_card: fn _, _ -> raise "private reason" end,
        prepare_message: fn _, _ -> throw("private reason") end,
        push_target: fn _, _ -> exit("private reason") end
      )

    for {op, params} <- [
          {:get_extended_agent_card, %{}},
          {:send_message, %{"message" => Message.new("go")}},
          {:send_message,
           %{
             "message" => Message.new("go"),
             "configuration" => %{"taskPushNotificationConfig" => @config}
           }}
        ] do
      assert %{"error" => error} = call(opts, op, params)
      refute inspect(error) =~ "private reason"
      assert Process.alive?(opts[:server])
    end

    assert :sys.get_state(opts[:server]).admitted == 0
  end

  test "unapproved targets, conflicting task IDs and bad credentials fail before admission", %{
    tmp_dir: dir
  } do
    opts = mount(dir, push_target: targets(self()))

    for rejected <- [
          %{@config | "url" => "http://127.0.0.1/"},
          Map.put(@config, "taskId", "other"),
          put_in(@config, ["authentication", "credentials"], "bad\r\nInjected: value")
        ] do
      params = %{
        "message" => Message.new("go"),
        "configuration" => %{"taskPushNotificationConfig" => rejected}
      }

      assert call(opts, :send_message, params)["error"]["code"] == -32_602
    end

    assert :sys.get_state(opts[:server]).admitted == 0
  end

  test "disabled push operations report the capability error", %{tmp_dir: dir} do
    opts = mount(dir, [])

    for op <- [@get, @list, @delete, @create] do
      assert call(opts, op, Map.put(@config, "taskId", "missing"))["error"]["code"] == -32_003
    end

    assert call(opts, :send_message, %{
             "message" => Message.new("hi"),
             "configuration" => %{"taskPushNotificationConfig" => @config}
           })["error"]["code"] == -32_003
  end
end
