defmodule Lemieux.A2A.BindingsTest do
  use ExUnit.Case, async: true

  alias Lemieux.A2A.{Bindings, GRPC, Handler, JSONRPC, Message, ProtoJSON, REST, Server, SSE}
  alias Lemieux.A2A.Task, as: A2ATask
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir
  @headers %{"A2A-Version" => "1.0"}
  @error_type "type.googleapis.com/google.rpc.ErrorInfo"

  setup %{tmp_dir: dir} do
    runtime = :"bindings_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    server =
      start_supervised!(
        {Server,
         [
           supervisor: runtime,
           server_name: nil,
           store: JSONL.new(dir),
           cwd: dir,
           provider: Scripted.new(List.duplicate(Scripted.complete("hello"), 4)),
           model: "test:model",
           interfaces: [{:http_json, "https://example.org/agent"}]
         ]}
      )

    %{opts: [server: server, principal: "client"]}
  end

  test "all eleven methods round-trip through the generated routes with opaque IDs" do
    assert length(Bindings.operations()) == 11

    for {operation, spec} <- Bindings.operations() do
      params = Map.new(spec.fields, &{&1, "t /?:cancel#%é"})
      params = Map.put(params, "tenant", "red /blue")
      assert {:ok, ^operation} = JSONRPC.from_method(spec.method)
      assert {:ok, verb, path, body} = REST.encode(operation, params)
      assert String.starts_with?(path, "/red%20%2Fblue/")
      assert {:ok, ^operation, ^params, _} = REST.decode(verb, path, body)
      assert Handler.stream?(operation) == spec.stream
    end

    assert {:ok, :subscribe_to_task, %{"id" => "a"}, _} =
             REST.decode("POST", "/tasks/a:subscribe", "{}")

    assert {:ok, :subscribe_to_task, %{"id" => "a"}, _} =
             REST.decode("GET", "/tasks/a:subscribe", "")

    assert {:ok, :get_task, %{"id" => "a:subscribe"}, _} =
             REST.decode("GET", "/tasks/a%3Asubscribe", nil)
  end

  test "typed filters use RFC 3986 and cannot replace path fields", %{opts: opts} do
    filters = %{
      "pageSize" => 42,
      "historyLength" => 0,
      "contextId" => "c + &",
      "includeArtifacts" => false,
      "status" => "TASK_STATE_WORKING"
    }

    assert {:ok, "GET", target, nil} = REST.encode(:list_tasks, filters)
    assert target =~ "contextId=c%20%2B%20%26"
    assert {:ok, :list_tasks, ^filters, _} = REST.decode("GET", target, nil)

    assert {200, _, %{"tasks" => [], "nextPageToken" => "", "pageSize" => 42}} =
             REST.dispatch("GET", target <> "&A2A-Version=1.0", "", %{}, opts)

    for {verb, path, body} <- [
          {"GET", "/tasks?pageSize=-1", ""},
          {"GET", "/tasks?pageSize=2&pageSize=1", ""},
          {"GET", "/tasks?includeArtifacts=1", ""},
          {"GET", "/tasks/t?id=other", ""},
          {"GET", "/tasks/%FF", ""},
          {"GET", "/tasks/%0", ""},
          {"GET", "/tasks/t", "{}"},
          {"POST", "/tasks/t:cancel", ~s({"id":"other"})},
          {"POST", "/message:send", "["},
          {"POST", "/message:send", "[]"}
        ] do
      assert {400, _, %{"error" => %{"status" => "INVALID_ARGUMENT"}}} =
               REST.dispatch(verb, path, body, @headers, opts)
    end

    assert {404, _, _} = REST.dispatch("GET", "/unknown", nil, @headers, opts)
    assert {401, _, _} = REST.dispatch("GET", "/tasks", nil, @headers, [])
  end

  test "protobuf retains the explicit data null branch even in task histories and streamed artifacts" do
    part = %{"data" => nil, "metadata" => %{"field" => nil}}
    message = Message.new(%{parts: [part, %{"data" => false}]})
    artifact = %{"artifactId" => "a", "parts" => [part]}

    task = %{
      "id" => "t",
      "history" => [message],
      "artifacts" => [artifact],
      "status" => %{"state" => "TASK_STATE_COMPLETED", "message" => message}
    }

    for {op, direction, fields} <- [
          {:send_message, :input, %{"message" => message}},
          {:send_message, :output, %{"message" => message}},
          {:get_task, :output, task},
          {:list_tasks, :output,
           %{"tasks" => [task], "nextPageToken" => "", "pageSize" => 1, "totalSize" => 1}},
          {:subscribe_to_task, :output, %{"artifactUpdate" => %{"artifact" => artifact}}},
          {:send_streaming_message, :output, %{"statusUpdate" => %{"status" => task["status"]}}}
        ] do
      assert {:ok, bytes} = GRPC.encode(op, direction, fields)
      assert {:ok, ^fields} = GRPC.decode(op, direction, bytes)
    end
  end

  test "the same message can be recovered on another binding despite protobuf defaults and numeric representation",
       %{opts: opts} do
    message =
      Message.new(%{
        parts: [%{text: "go", filename: ""}],
        metadata: %{"key" => [1, false, nil]},
        extensions: [],
        reference_task_ids: []
      })

    fields = %{"message" => message}

    assert {200, _, %{"task" => %{"id" => id}}} =
             REST.dispatch("POST", "/message:send", JSON.encode!(fields), @headers, opts)

    assert {:ok, bytes} = GRPC.encode(:send_message, :input, fields)
    assert {:ok, result} = GRPC.handle("SendMessage", bytes, @headers, opts)
    assert {:ok, %{"task" => %{"id" => ^id}}} = GRPC.decode(:send_message, :output, result)

    changed = put_in(fields, ["message", "metadata", "key"], [2, false, nil])
    assert {:ok, bytes} = GRPC.encode(:send_message, :input, changed)
    assert {:error, %{"code" => 3}} = GRPC.handle("SendMessage", bytes, @headers, opts)
    assert :sys.get_state(opts[:server]).admitted == 8
  end

  test "raw part fingerprints compare bytes and preserve different application data" do
    message = Message.new(%{parts: [%{"raw" => "-_8"}]})
    normalized = %{message | "parts" => [%{"raw" => "+/8="}]}
    changed = %{message | "parts" => [%{"raw" => "AQ=="}]}
    assert ProtoJSON.fingerprint(message) == ProtoJSON.fingerprint(normalized)
    refute ProtoJSON.fingerprint(message) == ProtoJSON.fingerprint(changed)
  end

  test "HTTP and gRPC expose the same task and A2A ErrorInfo", %{opts: opts} do
    params = %{"message" => Message.new("hi")}

    assert {200, %{"content-type" => "application/a2a+json"}, %{"task" => %{"id" => id}}} =
             REST.dispatch("POST", "/message:send", JSON.encode!(params), @headers, opts)

    assert {:ok, %{"id" => ^id} = task} =
             GRPC.dispatch("/lf.a2a.v1.A2AService/GetTask", %{"id" => id}, @headers, opts)

    assert {200, _, ^task} = REST.dispatch("GET", "/tasks/" <> id, nil, @headers, opts)

    assert {:error, %{"code" => 5, "details" => [info]}} =
             GRPC.dispatch("GetTask", %{"id" => "other"}, @headers, opts)

    assert %{"@type" => @error_type, "domain" => "a2a-protocol.org", "reason" => "TASK_NOT_FOUND"} =
             info

    assert {404, _, %{"error" => %{"code" => 404, "status" => "NOT_FOUND", "details" => [^info]}}} =
             REST.dispatch("GET", "/tasks/other", nil, @headers, opts)

    assert {:error, %{"code" => 9, "details" => [%{"reason" => "VERSION_NOT_SUPPORTED"}]}} =
             GRPC.dispatch("GetTask", %{"id" => id}, %{}, opts)

    assert {:error, %{"code" => 16}} = GRPC.dispatch("GetTask", %{"id" => id}, @headers, [])
    assert {:error, %{"code" => 12}} = GRPC.dispatch("Unknown", %{}, @headers, opts)
  end

  test "binary gRPC keeps optional zero, envelopes, trailers and partial message boundaries", %{
    opts: opts
  } do
    params = %{
      "message" => Message.new("hello"),
      "configuration" => %{"historyLength" => 0},
      "metadata" => %{"source" => ["a", true]}
    }

    assert {:ok, input} = GRPC.encode(:send_message, :input, params)
    assert {:ok, ^params} = GRPC.decode(:send_message, :input, input)
    assert {:ok, bytes} = GRPC.handle(GRPC.path(:send_message), input, @headers, opts)
    assert {:ok, %{"task" => task}} = GRPC.decode(:send_message, :output, bytes)
    assert task["status"]["state"] == "TASK_STATE_COMPLETED"
    refute Map.has_key?(task, "history")
    assert {:ok, raw} = GRPC.encode(:get_task, :input, %{"id" => "missing"})
    assert {:error, %{"code" => 5} = status} = GRPC.handle("GetTask", raw, @headers, opts)
    assert {:ok, trailer} = GRPC.encode_status(status)
    assert GRPC.reason(trailer) == "TASK_NOT_FOUND"
    assert GRPC.reason(<<255>>) == nil
    assert {:error, %{"code" => 3}} = GRPC.handle("GetTask", <<255>>, @headers, opts)

    assert {:ok, %{"tasks" => [], "nextPageToken" => "", "totalSize" => 0}} =
             GRPC.decode(:list_tasks, :output, "")

    assert {:ok, %{"configs" => [], "nextPageToken" => ""}} =
             GRPC.decode(:list_task_push_notification_configs, :output, "")

    assert {:ok, ""} = GRPC.encode(:delete_task_push_notification_config, :output, %{})
    assert {:ok, %{"description" => ""}} = GRPC.decode(:get_extended_agent_card, :output, "")
    assert {:error, :decode} = GRPC.decode(:get_task, :output, <<255>>)

    <<prefix::binary-size(4), tail::binary>> = GRPC.frame(input)
    assert {:ok, ^prefix, []} = GRPC.feed("", prefix, 1_000)
    assert {:ok, "", [^input, ^raw]} = GRPC.feed(prefix, tail <> GRPC.frame(raw), 1_000)
    assert {:error, :frame_limit} = GRPC.feed("", <<0, 1001::32>>, 1_000)
    assert {:error, :compression} = GRPC.feed("", <<1, 0::32>>, 1_000)
  end

  test "HTTP and gRPC streams start with a raw snapshot then broadcast updates", %{opts: opts} do
    params = %{"message" => Message.new("hi")}

    assert {200, %{"content-type" => "text/event-stream"}, %{"task" => json}} =
             REST.dispatch("POST", "/message:stream", JSON.encode!(params), @headers, opts)

    assert {:ok, task} = A2ATask.from_json(json)
    id = task.id
    assert_receive {:a2a, ^id, {:status, %A2ATask{state: :working}}}
    assert_receive {:a2a, ^id, {:delta, "hello"} = delta}
    assert %{"artifactUpdate" => %{"taskId" => ^id}} = SSE.response(task, delta)
    assert_receive {:a2a, ^id, {:status, %A2ATask{state: :completed}} = status}
    assert %{"statusUpdate" => %{"taskId" => ^id}} = SSE.response(task, status)

    assert {:ok, %{"task" => %{"id" => other}}} =
             GRPC.dispatch(
               "SendStreamingMessage",
               %{"message" => Message.new("new")},
               @headers,
               opts
             )

    assert_receive {:a2a, ^other, {:status, %A2ATask{state: :completed}}}
  end

  test "discovery prefers validators over dates and never invents a change date", %{opts: opts} do
    assert {200, headers, _} = REST.discovery([], opts)
    refute Map.has_key?(headers, "last-modified")
    modified = ~U[2026-05-30 05:20:02Z]
    opts = Keyword.put(opts, :last_modified, modified)
    assert {200, %{"last-modified" => date}, _} = REST.discovery([], opts)
    assert date == "Sat, 30 May 2026 05:20:02 GMT"
    assert {304, _, nil} = REST.discovery([{"If-Modified-Since", date}], opts)

    assert {200, _, _} =
             REST.discovery([{"If-Modified-Since", date}, {"If-None-Match", "old"}], opts)

    assert {200, _, _} = REST.discovery([{"If-Modified-Since", "invalid"}], opts)
  end

  test "public discovery supplies revalidation headers without authenticating extended access", %{
    opts: opts
  } do
    assert {200, %{"cache-control" => "public, max-age=300", "etag" => etag}, card} =
             REST.dispatch(
               "GET",
               "/.well-known/agent-card.json",
               nil,
               %{},
               Keyword.delete(opts, :principal)
             )

    assert [%{"protocolBinding" => "HTTP+JSON"}] = card["supportedInterfaces"]

    assert {304, _, nil} =
             REST.dispatch(
               "GET",
               "/.well-known/agent-card.json",
               nil,
               %{"If-None-Match" => etag},
               opts
             )

    assert {401, _, _} =
             REST.dispatch(
               "GET",
               "/extendedAgentCard",
               nil,
               @headers,
               Keyword.delete(opts, :principal)
             )
  end
end
