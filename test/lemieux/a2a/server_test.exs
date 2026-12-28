defmodule Lemieux.A2A.ServerTest do
  use ExUnit.Case, async: true
  alias Lemieux.A2A.{Card, Handler, JSONRPC, Message, Server}
  alias Lemieux.A2A.Task, as: A2ATask
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias LemieuxTest.{SessionFixtures, Sync}

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    runtime = SessionFixtures.new_runtime()
    %{runtime: runtime, dir: dir}
  end

  defp server(context, script, extra \\ []) do
    provider = Scripted.new(script)
    opts = Keyword.merge(server_options(context, provider), extra)
    {start_supervised!({Server, opts}), provider}
  end

  defp server_options(context, provider) do
    [
      server_name: nil,
      supervisor: context.runtime,
      provider: provider,
      model: "test:model",
      cwd: context.dir,
      store: JSONL.new(Path.join(context.dir, "private"))
    ]
  end

  defp ask(pid, message, opts \\ []), do: Server.ask(message, Keyword.put(opts, :server, pid))

  defp immediate(pid, text, opts \\ []),
    do:
      Server.request(
        :send_message,
        %{"message" => Message.new(text), "configuration" => %{"returnImmediately" => true}},
        Keyword.put(opts, :server, pid)
      )

  defp question(id \\ "q1") do
    Scripted.tool_call(id, "ask_user", %{
      "questions" => [
        %{"id" => "env", "question" => "Environment?", "type" => "text"},
        %{"id" => "release", "question" => "Release?", "type" => "text"}
      ]
    })
  end

  defp answer(task, environment, release) do
    Message.new(%{
      "taskId" => task.id,
      "parts" => [%{"data" => %{"answers" => [%{"text" => environment}, %{"text" => release}]}}]
    })
  end

  defp held_answer(text) do
    owner = self()

    fn _ ->
      send(owner, {:answer_ready, self()})

      receive do
        :answer -> Scripted.complete(text)
      after
        :timer.minutes(1) -> raise "the test did not release the provider"
      end
    end
  end

  defp waiting(context),
    do:
      server(context, [question(), Scripted.complete("continued")],
        tools: [Lemieux.Tools.Read, Lemieux.Tools.AskUser]
      )

  test "capabilities are filtered after resolving the harness; host tools, MCP and entries cannot widen them",
       context do
    {pid, provider} =
      server(context, [Scripted.complete("safe")],
        harness: %Lemieux.Harness{tools: []},
        host_tools: [Lemieux.Tools.Write],
        mcp_servers: [%{"invalid" => true}],
        entries: [Lemieux.Entry.new(:user, %{"text" => "private operator conversation"})],
        system: "private operator system"
      )

    assert {:ok, task} = ask(pid, "fresh peer question")
    assert task.state == :completed
    [request] = Scripted.requests(provider)
    assert request.tools == []
    refute inspect(request.entries) =~ "private operator"
    # The server stops the task's session before it answers, but the registry
    # drops the name only once it has seen the exit; on a slow runner the
    # lookup came first and found the pid (CI, Elixir floor, 2026-10-06).
    :ok = Sync.unregistered(Lemieux.Supervisor.registry(context.runtime), task.id)
    assert :error = Lemieux.session(context.runtime, task.id)
  end

  test "write tools are removed even when supplied directly", context do
    {pid, provider} =
      server(context, [Scripted.complete("safe")],
        tools: [Lemieux.Tools.Read, Lemieux.Tools.Write, Lemieux.Tools.Bash]
      )

    assert {:ok, _} = ask(pid, "hello")
    assert Enum.map(hd(Scripted.requests(provider)).tools, &Lemieux.Tool.name/1) == ["read"]
  end

  test "unknown and finished task ids never create sessions", context do
    {pid, provider} = server(context, [Scripted.complete("done")])
    assert {:ok, task} = ask(pid, "hello")

    assert {:error, error} =
             ask(pid, %{"taskId" => "missing", "parts" => [%{"text" => "continue"}]})

    assert error =~ "TaskNotFound"

    assert {:error, error} =
             ask(pid, %{"taskId" => task.id, "parts" => [%{"text" => "continue"}]})

    assert error =~ "UnsupportedOperation"
    assert length(Scripted.requests(provider)) == 1
    assert Process.alive?(pid)
  end

  test "cancellation immediately closes a parked question and a late reply cannot crash the server",
       context do
    {pid, _provider} = waiting(context)
    assert {:ok, task} = ask(pid, "ask questions")
    assert task.state == :input_required
    assert {:ok, canceled} = Server.cancel_task(task.id, server: pid)
    assert canceled.state == :canceled
    assert {:error, _} = ask(pid, %{"taskId" => task.id, "parts" => [%{"text" => "late"}]})
    assert {:error, error} = Server.cancel_task(task.id, server: pid)
    assert error =~ "TaskNotCancelable"
    assert Process.alive?(pid)
    assert :sys.get_state(pid).tasks[task.id].awaiting == nil
  end

  test "full questionnaires survive transport and invalid replies leave the task awaiting",
       context do
    {pid, _provider} = waiting(context)
    assert {:ok, task} = ask(pid, "ask questions")

    [%{"text" => "Environment?"}, %{"data" => data}] =
      A2ATask.to_json(task)["status"]["message"]["parts"]

    assert length(data["questions"]) == 2
    assert {:error, _} = ask(pid, %{"taskId" => task.id, "parts" => [%{"text" => "production"}]})
    assert {:ok, still_waiting} = Server.get_task(task.id, server: pid)
    assert still_waiting.state == :input_required

    assert {:ok, done} = ask(pid, answer(task, "production", "v2"))

    assert done.state == :completed
    assert done.message == nil
    assert A2ATask.text(done) == "continued"
  end

  test "ownership covers get, cancel, continuation and listing", context do
    {pid, _} = waiting(context)
    assert {:ok, task} = ask(pid, "ask", principal: "alice")

    for operation <- [:get_task, :cancel_task, :subscribe_to_task] do
      assert {:error, "TaskNotFound", _} =
               Server.request(operation, %{"id" => task.id},
                 server: pid,
                 principal: "bob",
                 stream: self()
               )
    end

    reply = answer(task, "production", "v2")
    assert {:error, "TaskNotFound" <> _} = ask(pid, reply, principal: "bob")
    assert {:ok, %{state: :completed, id: id}} = ask(pid, reply, principal: "alice")
    assert id == task.id

    assert {:ok, %{"tasks" => []}} = Server.list_tasks(%{}, server: pid, principal: "bob")
    assert {:ok, %{"tasks" => [json]}} = Server.list_tasks(%{}, server: pid, principal: "alice")
    assert json["id"] == task.id
  end

  test "execution deadlines finish tasks after the caller detaches", context do
    {pid, _} =
      server(context, [Scripted.delayed(:timer.minutes(1), Scripted.complete("late"))],
        task_timeout_ms: 30
      )

    assert {:ok, task} = immediate(pid, "hello", stream: self())
    assert_receive {:a2a, id, {:status, %A2ATask{state: :working}}}
    assert id == task.id
    assert_receive {:a2a, ^id, {:status, %A2ATask{state: :failed, message: message}}}
    assert message =~ "deadline"
    assert {:ok, %A2ATask{state: :failed}} = Server.get_task(id, server: pid)
  end

  test "unexpected session death becomes failure", context do
    {pid, _} = server(context, [[{:delay, :timer.minutes(1)}]])
    assert {:ok, task} = immediate(pid, "hello", stream: self())
    session = :sys.get_state(pid).tasks[task.id].session
    Process.exit(session, :kill)
    assert_receive {:a2a, id, {:status, %A2ATask{state: :failed}}}
    assert id == task.id
    assert Process.alive?(pid)
  end

  test "text streaming creates one artifact, appends deltas, and closes it before the final status",
       context do
    {pid, _} = server(context, [Scripted.complete("", fragments: ["one", "two"])])
    opts = [server: pid, principal: "client", version: "1.0"]
    params = %{"message" => Message.new("ask")}
    assert {:ok, first} = Handler.request(:send_streaming_message, params, opts)
    frames = Handler.responses(first, opts) |> Enum.to_list()
    assert List.last(frames)["statusUpdate"]["status"]["state"] == "TASK_STATE_COMPLETED"
    chunks = for %{"artifactUpdate" => chunk} <- frames, do: chunk

    assert Enum.map(chunks, fn chunk ->
             [%{"text" => text}] = chunk["artifact"]["parts"]
             {text, chunk["append"], chunk["lastChunk"]}
           end) == [{"one", false, false}, {"two", true, false}, {"", true, true}]

    assert [id] = Enum.uniq(Enum.map(chunks, & &1["artifact"]["artifactId"]))
    assert id == first["task"]["id"] <> ":0"
  end

  test "multiple subscribers receive updates and disconnect cleanly", context do
    {pid, _} = server(context, [held_answer("hello")])
    assert {:ok, task} = immediate(pid, "hello", stream: self())
    assert_receive {:answer_ready, worker}
    parent = self()
    id = task.id

    watcher =
      Task.async(fn ->
        receive do
          event -> event
        end
      end)

    assert {:ok, _} = Server.subscribe(id, watcher.pid, server: pid)
    assert {:a2a, ^id, {:status, %A2ATask{state: :working}}} = Task.await(watcher)
    assert {:ok, _} = Server.subscribe(task.id, self(), server: pid)

    # Completion clears every watcher, so observe the disconnect before releasing the turn.
    :ok = Sync.state(pid, fn state -> Map.values(state.tasks[id].watchers) == [parent] end)
    send(worker, :answer)
    assert_receive {:a2a, ^id, {:delta, "hello"}}
    assert_receive {:a2a, ^id, {:status, %A2ATask{state: :completed}}}
    assert :sys.get_state(pid).tasks[task.id].watchers == %{}
  end

  test "admission, output and request allowances are enforced", context do
    {pid, _} =
      server(context, [held_answer("too much output")],
        max_concurrency: 1,
        max_total_requests: 8,
        max_output_bytes: 5
      )

    assert {:ok, task} = immediate(pid, "hello", stream: self())
    id = task.id
    assert_receive {:answer_ready, worker}
    assert {:error, "UnsupportedOperation", "agent is at capacity"} = immediate(pid, "second")
    send(worker, :answer)

    assert_receive {:a2a, ^id,
                    {:status, %A2ATask{state: :failed, message: "Task output limit exceeded"}}}

    assert {:error, "UnsupportedOperation", "server request allowance exhausted"} =
             immediate(pid, "third")

    assert {:ok, %A2ATask{state: :failed}} = Server.get_task(id, server: pid)
  end

  test "a mounted server advertises only its own tenant and a compatible version", c do
    for {invalid, n} <-
          Enum.with_index([
            [],
            [:malformed],
            [{:jsonrpc, "https://example.org", %{"tenant" => "wrong"}}],
            [{:grpc, "https://example.org", %{"protocolVersion" => "0.3"}}],
            [{:http_json, "https://example.org", %{"url" => "https://unexpected.example.org"}}]
          ]) do
      assert {:error, {{:invalid_a2a_option, :interfaces}, _}} =
               start_supervised({Server, [server_name: nil, tenant: "team", interfaces: invalid]},
                 id: n
               )
    end

    {pid, _} =
      server(c, [],
        tenant: "team",
        interfaces: [{:jsonrpc, "https://example.org", %{"protocolVersion" => "1.0.1"}}]
      )

    assert {:ok, card} = Server.card(server: pid)
    assert {:ok, "https://example.org", opts} = Card.select(card)
    assert opts[:tenant] == "team"
  end

  test "concurrent sends and streaming retries share a reservation and recover the same task",
       c do
    dir = Path.join(c.dir, "journal")

    {pid, provider} =
      server(c, [Scripted.complete("first"), Scripted.complete("second")], task_directory: dir)

    message = Message.new("hello")
    opts = [server: pid, principal: "alice", version: "1.0"]

    ids =
      1..8
      |> Task.async_stream(fn n ->
        body =
          JSONRPC.request(:send_message, %{"message" => message}, to_string(n))
          |> JSONRPC.encode()

        Handler.dispatch(body, opts)["result"]["task"]["id"]
      end)
      |> Enum.map(fn {:ok, id} -> id end)

    assert [id] = Enum.uniq(ids)
    assert is_binary(id)
    assert {:ok, other} = ask(pid, message, principal: "bob")
    refute other.id == id

    assert {:error, "InvalidParams", _} =
             immediate(pid, Map.put(message, "taskId", other.id), principal: "alice")

    assert {:error, "InvalidParams", _} =
             immediate(pid, %{message | "parts" => [%{"text" => "changed"}]}, principal: "alice")

    assert length(Scripted.requests(provider)) == 2
    assert :sys.get_state(pid).admitted == 16
    stop_supervised!(Server)
    {recovered, unused} = server(c, [], task_directory: dir)

    body =
      JSONRPC.request(:send_streaming_message, %{"message" => message}, "retry")
      |> JSONRPC.encode()

    assert %{
             "result" => %{
               "task" => %{"id" => ^id, "status" => %{"state" => "TASK_STATE_COMPLETED"}}
             }
           } =
             Handler.open_stream(body, server: recovered, principal: "alice", version: "1.0")

    assert Scripted.requests(unused) == []
  end

  test "an accepted answer cannot answer a later questionnaire or replay after recovery", c do
    dir = Path.join(c.dir, "journal")

    {pid, provider} =
      server(c, [question(), question("q2"), Scripted.complete("ok")],
        tools: [Lemieux.Tools.AskUser],
        task_directory: dir
      )

    assert {:ok, task} = ask(pid, "ask twice")

    answer = answer(task, "prod", "v1")

    assert {:ok, %{state: :input_required} = pending} = ask(pid, answer)
    assert {:ok, ^pending} = ask(pid, answer)
    assert length(Scripted.requests(provider)) == 2
    assert {:ok, %{state: :completed}} = ask(pid, Map.delete(answer, "messageId"))
    stop_supervised!(Server)
    {recovered, unused} = server(c, [], task_directory: dir)
    assert {:ok, %{state: :completed}} = ask(recovered, answer)
    assert Scripted.requests(unused) == []
  end

  test "journal recovery preserves ownership and fails lost executions without replay", context do
    directory = Path.join(context.dir, "journal")

    {pid, provider} =
      server(context, [[{:delay, :timer.minutes(1)}]],
        task_directory: directory,
        max_total_requests: 8
      )

    message = Message.new("hello")
    assert {:ok, task} = immediate(pid, message, principal: "alice")
    GenServer.stop(pid)
    stop_supervised(Server)

    {recovered, unused} =
      server(context, [Scripted.complete("must not replay")],
        task_directory: directory,
        max_total_requests: 8
      )

    assert {:ok, failed} = Server.get_task(task.id, server: recovered, principal: "alice")
    assert failed.state == :failed
    assert failed.message =~ "restart"
    assert {:ok, ^failed} = ask(recovered, message, principal: "alice")
    assert {:error, _} = Server.get_task(task.id, server: recovered, principal: "bob")
    assert {:error, "UnsupportedOperation", _} = immediate(recovered, "new task")
    assert length(Scripted.requests(provider)) <= 1
    assert Scripted.requests(unused) == []
    assert Bitwise.band(File.stat!(Path.join(directory, "tasks.json")).mode, 0o777) == 0o600
  end

  test "invalid roles, large messages and incompatible output modes consume no task slot", ctx do
    {pid, provider} = server(ctx, [Scripted.complete("ok")], max_input_bytes: 512, max_tasks: 1)
    message = Message.new("hello")

    assert {:error, "InvalidParams", "send a user message"} =
             immediate(pid, %{message | "role" => "ROLE_AGENT"})

    assert {:error, "InvalidParams", "message exceeds input limit"} =
             immediate(pid, String.duplicate("a", 512))

    assert {:error, "ContentTypeNotSupported", "no mutually supported output mode"} =
             Server.request(
               :send_message,
               %{
                 "message" => message,
                 "configuration" => %{"acceptedOutputModes" => ["image/png"]}
               },
               server: pid
             )

    assert {:ok, %{"tasks" => []}} = Server.list_tasks(%{}, server: pid)
    assert Scripted.requests(provider) == []
    assert {:ok, task} = ask(pid, message)
    assert task.state == :completed

    assert {:error, "UnsupportedOperation", "task retention is at capacity"} =
             immediate(pid, "new")

    assert {:ok, ^task} = ask(pid, message)
    assert length(Scripted.requests(provider)) == 1
  end

  test "watchers are bounded per task and releasing a subscription restores capacity", context do
    {pid, _} = server(context, [[{:delay, 60_000}]])
    message = Message.new("watch")
    assert {:ok, task} = immediate(pid, message)
    params = %{"id" => task.id}

    assert {:error, "InvalidParams", "a watcher pid is required"} =
             Server.request(:subscribe_to_task, params, server: pid)

    watchers =
      for _ <- 1..16 do
        Task.async(fn ->
          receive do
            :done -> :ok
          after
            60_000 -> :expired
          end
        end)
      end

    try do
      for watcher <- watchers do
        assert {:ok, _} = Server.subscribe(task.id, watcher.pid, server: pid, snapshot: true)
      end

      assert {:error, "UnsupportedOperation: task subscriber limit reached"} =
               Server.subscribe(task.id, self(), server: pid)

      assert {:error, "UnsupportedOperation", "task subscriber limit reached"} =
               immediate(pid, message, stream: self())

      assert {:ok, _} =
               Server.request(:unsubscribe, params, server: pid, stream: hd(watchers).pid)

      assert {:ok, _} = Server.subscribe(task.id, self(), server: pid)
      assert_receive {:a2a, _, {:status, %A2ATask{state: :working}}}
      assert {:ok, _} = Server.cancel_task(task.id, server: pid)
      assert_receive {:a2a, _, {:status, %A2ATask{state: :canceled}}}
    after
      Enum.each(watchers, &send(&1.pid, :done))
      assert List.duplicate(:ok, 16) == Task.await_many(watchers)
    end
  end

  test "a caller deadline and an unavailable runtime carry different recovery advice", ctx do
    {pid, _provider} = server(ctx, [])
    :ok = :sys.suspend(pid)

    try do
      assert {:error, "InternalError", "caller timed out; retrieve the task before retrying"} =
               Server.request(:card, %{}, server: pid, timeout: 0)
    after
      :ok = :sys.resume(pid)
    end

    stop_supervised!(Server)

    assert {:error, "InternalError", "this runtime is not answering to other agents"} =
             Server.request(:card, %{}, server: pid)
  end

  test "retention prunes results and frees task slots", context do
    retention = :timer.minutes(1)

    {pid, _} =
      server(context, [question(), Scripted.complete("one"), Scripted.complete("two")],
        tools: [Lemieux.Tools.AskUser],
        max_tasks: 1,
        retention_ms: retention
      )

    message = Message.new("one")
    assert {:ok, %{state: :input_required} = waiting} = ask(pid, message)

    # A live task survives its original expiry and receives a full interval on completion.
    :sys.replace_state(pid, fn state -> put_in(state.tasks[waiting.id].expires, 0) end)
    started = System.system_time(:millisecond)
    assert {:ok, %{state: :completed} = first} = ask(pid, answer(waiting, "prod", "v1"))
    finished = System.system_time(:millisecond)
    assert {:ok, ^first} = ask(pid, message)
    assert {:error, "UnsupportedOperation" <> _} = ask(pid, "other")

    # Age just the retained result. The real lookup must prune it, free
    # the only slot and release the idempotency binding on the message.
    expires = :sys.get_state(pid).tasks[first.id].expires
    assert (expires - retention) in started..finished
    :sys.replace_state(pid, fn state -> put_in(state.tasks[first.id].expires, 0) end)
    assert {:error, "TaskNotFound" <> _} = Server.get_task(first.id, server: pid)
    assert {:ok, second} = ask(pid, message)
    refute second.id == first.id

    # An idle server must also release expired results without a lookup.
    # Deliver the periodic tick and inspect state before any client call.
    :sys.replace_state(pid, fn state -> put_in(state.tasks[second.id].expires, 0) end)
    send(pid, :prune)
    refute Map.has_key?(:sys.get_state(pid).tasks, second.id)
  end

  test "private paths and symlink aliases are blocked while source can be read", context do
    File.write!(Path.join(context.dir, ".env"), "secret")
    File.ln_s!(".env", Path.join(context.dir, "alias"))
    File.write!(Path.join(context.dir, "public.ex"), "source")
    {pid, _} = server(context, [])
    env = :sys.get_state(pid).session_opts[:environment]
    assert {:error, :data_scope_denied} = Lemieux.Environment.read_file(env, context.dir, ".env")
    assert {:error, :data_scope_denied} = Lemieux.Environment.read_file(env, context.dir, "alias")
    assert {:ok, "source"} = Lemieux.Environment.read_file(env, context.dir, "public.ex")
    assert {:error, :read_only} = Lemieux.Environment.write_file(env, context.dir, "new", "bad")
    assert {:error, :read_only} = Lemieux.Environment.run(env, "touch bad", [])
  end

  test "host adapter requires authentication, handles versions and unsupported capabilities",
       context do
    {pid, _} = server(context, [Scripted.complete("done")])

    body =
      JSONRPC.request(:send_message, %{"message" => Message.new("hello")}, "1")
      |> JSONRPC.encode()

    assert Handler.dispatch(body, server: pid)["error"]["code"] == -32_600

    for version <- [nil, "", "0.3", "1.1", "1.0.1.0"] do
      assert Handler.dispatch(body, server: pid, principal: "alice", version: version)["error"][
               "code"
             ] == -32_009
    end

    assert Handler.dispatch(body, server: pid, principal: "alice")["error"]["code"] == -32_009

    assert Handler.dispatch(body, server: pid, principal: "alice", version: "1.0.1")["result"][
             "task"
           ]["status"][
             "state"
           ] == "TASK_STATE_COMPLETED"

    body = JSONRPC.request(:get_extended_agent_card, %{}, "2") |> JSONRPC.encode()

    assert Handler.dispatch(body, server: pid, principal: "alice", version: "1.0")["error"][
             "code"
           ] == -32_004
  end

  test "cards omit operator route and absolute paths and have valid defaults", context do
    {pid, _} = server(context, [], harness: %Lemieux.Harness{tools: []})
    assert {:ok, card} = Server.card(server: pid)
    assert is_binary(card.name)
    assert [%{id: "text", tags: ["text"]}] = card.skills
    encoded = Card.to_json(card) |> JSON.encode!()
    refute encoded =~ context.dir
    refute encoded =~ "test:model"
  end

  test "usage reports preserve unknown cost and disclose missing measurements", context do
    {pid, _} =
      server(context, [
        Scripted.complete("reported",
          usage: %{input_tokens: 10, output_tokens: 2, cost_usd: 0.1}
        ),
        Scripted.complete("unmeasured")
      ])

    assert {:ok, measured} = ask(pid, "one")
    assert measured.metadata["lemieux"]["usage"]["cost_usd"] == 0.1
    assert measured.metadata["lemieux"]["requests_started"] == 1
    assert measured.metadata["lemieux"]["usage_complete"] == true
    assert {:ok, unknown} = ask(pid, "two")
    assert unknown.metadata["lemieux"]["usage"]["cost_usd"] == nil
    assert unknown.metadata["lemieux"]["usage_complete"] == false
  end

  test "list cursor tracks status time even when the older task finishes last", context do
    {pid, _} =
      server(context, [question(), Scripted.complete("done")], tools: [Lemieux.Tools.AskUser])

    assert {:ok, pending} = ask(pid, "one")
    assert {:ok, other} = ask(pid, "two")
    assert {:ok, last} = Server.cancel_task(pending.id, server: pid)
    assert {:ok, %{"tasks" => [first, second]}} = Server.list_tasks(%{}, server: pid)
    assert [first["id"], second["id"]] == [last.id, other.id]

    filter = %{"statusTimestampAfter" => last.timestamp}
    assert {:ok, %{"tasks" => [only]}} = Server.list_tasks(filter, server: pid)
    assert only["id"] == last.id

    assert {:error, _} =
             Server.list_tasks(%{"statusTimestampAfter" => "2020-05-01T01:00:00+01:00"},
               server: pid
             )
  end

  test "wire history ignores unknown fields and preserves application metadata", context do
    {pid, _} = server(context, [Scripted.complete("done")])

    message =
      Message.new(%{
        message_id: "mine",
        parts: [%{text: "hi", future: 1}],
        future: "unused",
        metadata: %{"custom_key" => "kept"}
      })

    body = JSONRPC.request(:send_message, %{"message" => message}, 1) |> JSONRPC.encode()
    opts = [server: pid, principal: "agent", version: "1.0"]
    task = Handler.dispatch(body, opts)["result"]["task"]
    assert [entry] = task["history"]
    assert entry["messageId"] == "mine"
    refute Map.has_key?(entry, "future")
    assert entry["parts"] == [%{"text" => "hi"}]
    assert entry["metadata"]["custom_key"] == "kept"
    assert task["metadata"]["lemieux"]["requestsStarted"] == 1
    assert Map.has_key?(task["metadata"]["lemieux"]["usage"], "inputTokens")
    assert {:ok, decoded} = A2ATask.from_json(task)
    assert decoded.metadata["lemieux"]["requests_started"] == 1
  end

  test "a direct reply is a single Message, idempotent and scoped, with no task or reservation",
       context do
    dir = Path.join(context.dir, "replies")

    callback = fn message, info ->
      assert info.metadata == %{"hint" => "test"}
      assert info.extensions == ["urn:example"]
      {:message, Message.agent("#{info.principal}: #{Message.text(message)}")}
    end

    extra = [
      task_directory: dir,
      prepare_message: callback,
      extensions: [%{"uri" => "urn:example"}]
    ]

    {pid, provider} = server(context, [], extra)
    message = Message.new("short")
    params = %{"message" => message, "metadata" => %{"hint" => "test"}}

    opts = [
      server: pid,
      principal: "alice",
      version: "1.0",
      extensions: ["urn:example", "urn:other"]
    ]

    assert {:ok, %{"message" => direct} = first} =
             Handler.request(:send_streaming_message, params, opts)

    assert [^first] = Enum.to_list(Handler.responses(first, opts))
    assert is_binary(direct["contextId"])
    refute Map.has_key?(direct, "taskId")
    assert Message.text(direct) == "alice: short"
    assert {:ok, ^first} = Handler.request(:send_message, params, opts)
    bob = Keyword.put(opts, :principal, "bob")
    assert {:ok, %{"message" => other} = second} = Handler.request(:send_message, params, bob)
    assert Message.text(other) == "bob: short"
    assert {:ok, %{"tasks" => []}} = Server.list_tasks(%{}, opts)
    assert :sys.get_state(pid).admitted == 0
    assert Scripted.requests(provider) == []
    stop_supervised!(Server)
    {pid, unused} = server(context, [], task_directory: dir)
    assert {:ok, ^first} = Handler.request(:send_message, params, Keyword.put(opts, :server, pid))
    assert {:ok, ^second} = Handler.request(:send_message, params, Keyword.put(bob, :server, pid))
    assert Scripted.requests(unused) == []

    assert {:error, "InvalidParams" <> _} =
             ask(pid, %{message | "parts" => [%{"text" => "changed"}]}, principal: "alice")
  end

  test "host media conversion delivers structured artifacts without leaking intermediate text",
       context do
    parent = self()

    prepare = fn message, info ->
      send(parent, {:prepared, message, info.accepted_output_modes})

      {:prompt, "supplied document",
       fn text ->
         [%{"artifactId" => "answer", "parts" => [%{"data" => %{"length" => byte_size(text)}}]}]
       end}
    end

    {pid, _} =
      server(context, [Scripted.complete("private")],
        prepare_message: prepare,
        input_modes: ["application/octet-stream"],
        output_modes: ["application/json"]
      )

    message = Message.new(%{parts: [%{raw: "AQI=", filename: "in.bin"}]})

    params = %{
      "message" => message,
      "configuration" => %{"acceptedOutputModes" => ["application/json"]}
    }

    opts = [server: pid, principal: "caller", version: "1.0"]
    unsupported = Message.new(%{parts: [%{raw: "AQI=", media_type: "image/png"}]})

    assert {:error, "ContentTypeNotSupported", _} =
             Handler.request(:send_message, %{params | "message" => unsupported}, opts)

    refute_receive {:prepared, _, _}, 20

    assert {:ok, first} = Handler.request(:send_streaming_message, params, opts)
    assert_receive {:prepared, ^message, ["application/json"]}
    frames = Enum.to_list(Handler.responses(first, opts))
    refute JSON.encode!(frames) =~ "private"

    assert %{
             "artifactUpdate" => %{"lastChunk" => true, "append" => false, "artifact" => artifact}
           } =
             Enum.find(frames, & &1["artifactUpdate"])

    assert artifact["parts"] == [%{"data" => %{"length" => 7}}]
    assert {:ok, %{artifacts: [^artifact]}} = Server.get_task(first["task"]["id"], opts)
    assert {:ok, card} = Server.card(opts)
    assert card.output_modes == ["application/json"]
  end

  test "only an out-of-band decision can authorize the original task and its live stream",
       context do
    dir = Path.join(context.dir, "private-ledger")
    prepare = fn _, _ -> {:auth_required, "Approve in the app", {:prompt, "authorized work"}} end

    {pid, provider} =
      server(context, [Scripted.complete("done")],
        task_directory: dir,
        prepare_message: prepare,
        authorization_message: fn _task, message ->
          if Message.text(message) == "decline", do: :deny, else: {:wait, "Still waiting"}
        end
      )

    opts = [server: pid, principal: "alice", version: "1.0"]
    message = Message.new("read private resource")

    assert {:ok, %{"task" => first} = response} =
             Handler.request(:send_streaming_message, %{"message" => message}, opts)

    id = first["id"]
    assert first["status"]["state"] == "TASK_STATE_AUTH_REQUIRED"
    assert Message.text(first["status"]["message"]) == "Approve in the app"
    assert [^response] = Handler.responses(response, opts) |> Enum.to_list()
    assert {:ok, %{id: ^id, state: :auth_required}} = Server.ask(message, opts)

    assert {:error, "TaskNotFound" <> _} =
             Server.resolve_authorization(id, :granted, Keyword.put(opts, :principal, "bob"))

    assert {:error, "TaskNotFound" <> _} = Server.resolve_authorization(id, :granted, server: pid)

    assert {:error, "MethodNotFound", _} =
             Handler.request(:resolve_authorization, %{"id" => id}, opts)

    assert {:error, "InvalidParams" <> _} =
             Server.ask(%{task_id: id, context_id: "other", parts: [%{text: "spoof"}]}, opts)

    followup = Message.new(%{task_id: id, parts: [%{text: "untrusted in-band token"}]})

    assert {:ok, %{state: :auth_required, message: "Still waiting"} = paused} =
             Server.ask(followup, opts)

    assert {:ok, ^paused} = Server.ask(followup, opts)
    assert Scripted.requests(provider) == []
    journal = File.read!(Path.join(dir, "tasks.json"))
    refute journal =~ "untrusted in-band token"
    refute journal =~ "authorized work"
    assert {:ok, subscribed} = Handler.request(:subscribe_to_task, %{"id" => id}, opts)
    assert {:ok, %{state: :working}} = Server.resolve_authorization(id, :granted, opts)
    frames = Handler.responses(subscribed, opts) |> Enum.to_list()
    assert List.last(frames)["statusUpdate"]["status"]["state"] == "TASK_STATE_COMPLETED"
    assert {:ok, %{state: :completed, history: [^message]}} = Server.get_task(id, opts)
    assert [request] = Scripted.requests(provider)
    assert List.last(request.entries).payload["text"] == "authorized work"

    assert {:error, "UnsupportedOperation" <> _} =
             Server.resolve_authorization(id, :granted, opts)

    assert {:ok, %{state: :auth_required, id: denied}} = Server.ask("next", opts)
    assert {:ok, %{state: :rejected}} = Server.resolve_authorization(denied, :denied, opts)
    assert {:ok, %{state: :auth_required, id: declined}} = Server.ask("again", opts)

    assert {:ok, %{state: :rejected}} =
             Server.ask(%{task_id: declined, parts: [%{text: "decline"}]}, opts)

    assert length(Scripted.requests(provider)) == 1
  end

  test "authorization is revoked by cancellation and restart", context do
    dir = Path.join(context.dir, "ledger")
    opts = [principal: "alice"]
    prepare = fn _, _ -> {:auth_required, "Visit the secure portal", {:prompt, "pending"}} end
    {pid, provider} = server(context, [], task_directory: dir, prepare_message: prepare)
    assert {:ok, %{state: :auth_required, id: canceled}} = ask(pid, "first", opts)
    assert {:ok, %{state: :canceled}} = Server.cancel_task(canceled, [server: pid] ++ opts)
    assert {:error, _} = Server.resolve_authorization(canceled, :granted, [server: pid] ++ opts)
    assert {:ok, %{state: :auth_required, id: lost}} = ask(pid, "second", opts)

    assert {:ok, %{state: :auth_required}} =
             ask(pid, %{task_id: lost, parts: [%{text: "ready"}]}, opts)

    assert Scripted.requests(provider) == []
    stop_supervised!(Server)
    {pid, provider} = server(context, [], task_directory: dir, prepare_message: prepare)
    assert {:ok, %{state: :failed}} = Server.get_task(lost, [server: pid] ++ opts)
    assert {:error, _} = Server.resolve_authorization(lost, :granted, [server: pid] ++ opts)
    assert Scripted.requests(provider) == []
  end

  test "host output must match the negotiated media type", context do
    prepare = fn msg, _ ->
      case Message.text(msg) do
        "direct" ->
          {:message, Message.agent("no")}

        "artifact" ->
          {:prompt, "no",
           fn _ ->
             [%{"artifactId" => "mismatch", "parts" => [%{"text" => "no"}]}]
           end}

        "stream" ->
          {:prompt, "no"}
      end
    end

    {pid, provider} =
      server(context, [Scripted.complete("private")],
        prepare_message: prepare,
        output_modes: ["text/plain", "application/json"]
      )

    call = fn text ->
      Server.request(
        :send_message,
        %{
          "message" => Message.new(text),
          "configuration" => %{"acceptedOutputModes" => ["Application/JSON"]}
        },
        server: pid
      )
    end

    assert {:error, "InvalidAgentResponse", _} = call.("direct")
    assert {:error, "ContentTypeNotSupported", _} = call.("stream")
    assert {:ok, %{state: :failed, artifacts: []}} = call.("artifact")
    assert length(Scripted.requests(provider)) == 1
  end

  test "host rejection is terminal, malformed or oversized host output fails closed", context do
    prepare = fn msg, _info ->
      case Message.text(msg) do
        "reject" ->
          {:reject, "out of scope"}

        "bad" ->
          {:message, msg}

        "large" ->
          {:prompt, "ok",
           fn _ ->
             [%{"artifactId" => "a", "parts" => [%{"text" => String.duplicate("x", 500)}]}]
           end}
      end
    end

    {pid, provider} =
      server(context, [Scripted.complete("ok")], prepare_message: prepare, max_output_bytes: 250)

    assert {:ok, %{id: id, state: :rejected}} = ask(pid, "reject")
    assert {:ok, %{state: :rejected}} = Server.get_task(id, server: pid)
    assert {:error, "InvalidAgentResponse" <> _} = ask(pid, "bad")
    assert {:ok, %{state: :failed, artifacts: []}} = ask(pid, "large")
    assert length(Scripted.requests(provider)) == 1
  end

  test "list pagination, history and artifact projection follow protocol defaults", context do
    {pid, _} = server(context, [Scripted.complete("one"), Scripted.complete("two")])
    assert {:ok, one} = ask(pid, "one")
    assert {:ok, two} = ask(pid, "two")
    assert {:ok, page} = Server.list_tasks(%{"pageSize" => 1, "historyLength" => 0}, server: pid)
    [first] = page["tasks"]
    assert first["id"] == two.id
    refute Map.has_key?(first, "artifacts")
    refute Map.has_key?(first, "history")
    assert page["totalSize"] == 2
    assert page["nextPageToken"] not in ["", two.id]

    assert {:error, "InvalidParams" <> _} =
             Server.list_tasks(%{"pageToken" => "invalid"}, server: pid)

    assert {:ok, %{"tasks" => []}} =
             Server.list_tasks(%{"pageToken" => page["nextPageToken"]},
               server: pid,
               principal: "bob"
             )

    assert {:ok, next} =
             Server.list_tasks(
               %{
                 "pageSize" => 1,
                 "pageToken" => page["nextPageToken"],
                 "includeArtifacts" => true
               },
               server: pid
             )

    [last] = next["tasks"]
    assert Enum.sort([first["id"], last["id"]]) == Enum.sort([one.id, two.id])
    assert [%{"parts" => [%{"text" => "one"}]}] = last["artifacts"]
    assert next["nextPageToken"] == ""
    assert {:error, error} = Server.subscribe(two.id, self(), server: pid)
    assert error =~ "UnsupportedOperation"

    assert {:ok, %{"tasks" => []}} =
             Server.list_tasks(%{"statusTimestampAfter" => "2999-01-01T00:00:00Z"}, server: pid)
  end

  test "host streaming prepares a snapshot and removes subscriptions on disconnect", context do
    {pid, _} = server(context, [Scripted.delayed(:timer.minutes(1), Scripted.complete("answer"))])

    body =
      JSONRPC.request(:send_streaming_message, %{"message" => Message.new("hello")}, "stream")
      |> JSONRPC.encode()

    envelope = Handler.open_stream(body, server: pid, principal: "host", version: "1.0")
    id = envelope["result"]["task"]["id"]
    assert is_binary(id)
    assert map_size(:sys.get_state(pid).tasks[id].watchers) == 1
    assert {:ok, _} = Handler.close_stream(id, server: pid, principal: "host")
    assert :sys.get_state(pid).tasks[id].watchers == %{}
    assert {:ok, canceled} = Server.cancel_task(id, server: pid, principal: "host")
    assert canceled.state == :canceled
  end

  test "read allowlists are rooted and directory discovery cannot reveal excluded files",
       context do
    File.mkdir_p!(Path.join(context.dir, "lib"))
    File.mkdir_p!(Path.join(context.dir, "private/lib"))
    File.write!(Path.join(context.dir, "lib/public.ex"), "source")
    File.write!(Path.join(context.dir, "private/lib/private.ex"), "private")
    {pid, _} = server(context, [], read_paths: ["lib/**"])
    env = :sys.get_state(pid).session_opts[:environment]
    assert {:ok, "source"} = Lemieux.Environment.read_file(env, context.dir, "lib/public.ex")

    assert {:error, :data_scope_denied} =
             Lemieux.Environment.read_file(env, context.dir, "private/lib/private.ex")

    assert {:ok, entries} = Lemieux.Environment.list_dir(env, context.dir, ".")
    assert Enum.map(entries, & &1.name) == ["lib"]
    assert {:ok, entries} = Lemieux.Environment.list_dir(env, context.dir, "lib")
    assert Enum.map(entries, & &1.name) == ["public.ex"]
  end

  test "cards follow profile and disabled tool restrictions", context do
    {pid, provider} = server(context, [Scripted.complete("hello")], disabled_tools: ["read"])
    assert {:ok, card} = Server.card(server: pid)
    assert [%{id: "text", tags: ["text"]}] = card.skills
    assert {:ok, _} = ask(pid, "hello")
    assert hd(Scripted.requests(provider)).tools == []
  end

  # `Lemieux.start_session/1` raises in its caller for these, and a server's
  # caller is its own handle_call: mounted without a model, it used to die on
  # every remote ask. A configuration mistake stops the child at mount instead.
  test "a server whose task sessions could not start refuses to mount", context do
    base = server_options(context, Scripted.new([]))

    for {key, value} <- [model: nil, provider: nil, provider: Scripted, store: JSONL] do
      opts = Keyword.put(base, key, value)

      assert {:error, {{:invalid_session_options, ^key}, _child}} =
               start_supervised({Server, opts}, id: {key, value})
    end

    assert {:ok, _pid} = start_supervised({Server, base}, id: :valid)
  end

  test "policy denies uppercase secrets, in-repo symlinks to secrets, and supports stream_file",
       context do
    File.write!(Path.join(context.dir, ".env"), "secret")
    File.mkdir_p!(Path.join(context.dir, "sub/.Git"))
    File.write!(Path.join(context.dir, "sub/.ENV"), "upper-secret")
    File.write!(Path.join(context.dir, "sub/.Git/config"), "[core]")
    File.write!(Path.join(context.dir, "ID_RSA"), "private-key")
    File.write!(Path.join(context.dir, "Secret.PEM"), "pem-key")
    File.ln_s!(".env", Path.join(context.dir, "notes.txt"))
    File.mkdir_p!(Path.join(context.dir, "docs"))
    File.write!(Path.join(context.dir, "docs/public.ex"), "streamed source")
    File.write!(Path.join(context.dir, "outside.ex"), "outside docs")
    File.ln_s!("../outside.ex", Path.join(context.dir, "docs/escape.ex"))

    {pid, _} = server(context, [])
    env = :sys.get_state(pid).session_opts[:environment]

    for denied <- ["sub/.ENV", "sub/.Git/config", "ID_RSA", "Secret.PEM", "notes.txt"] do
      assert {:error, :data_scope_denied} =
               Lemieux.Environment.read_file(env, context.dir, denied)

      assert {:error, :data_scope_denied} =
               Lemieux.Environment.stream_file(env, context.dir, denied)
    end

    assert {:ok, stream} = Lemieux.Environment.stream_file(env, context.dir, "docs/public.ex")
    refute is_list(stream)
    assert Enum.into(stream, "") == "streamed source"

    stop_supervised!(Server)
    {scoped_pid, _} = server(context, [], read_paths: ["docs/**"])
    scoped_env = :sys.get_state(scoped_pid).session_opts[:environment]

    assert {:error, :data_scope_denied} =
             Lemieux.Environment.read_file(scoped_env, context.dir, "docs/escape.ex")
  end

  test "SendStreamingMessage returning auth_required completes promptly without hanging",
       context do
    prepare = fn _, _ -> {:auth_required, "Approve out of band", {:prompt, "protected"}} end

    {pid, _} =
      server(context, [Scripted.complete("unused")],
        prepare_message: prepare,
        authorization_message: fn _task, _message -> {:wait, "Still waiting"} end
      )

    opts = [server: pid, principal: "alice", version: "1.0"]

    assert {:ok, %{"task" => %{"status" => %{"state" => "TASK_STATE_AUTH_REQUIRED"}}} = first} =
             Handler.request(:send_streaming_message, %{"message" => Message.new("run")}, opts)

    id = first["task"]["id"]
    frames = Handler.responses(first, Keyword.put(opts, :stream_timeout, 500)) |> Enum.to_list()
    assert frames == [first]
    assert :sys.get_state(pid).tasks[id].watchers == %{}
    refute_receive {:a2a, _, _}, 20

    assert {:ok, subscribed} = Handler.request(:subscribe_to_task, %{"id" => id}, opts)

    assert {:ok, %{state: :auth_required}} =
             Server.ask(%{task_id: id, parts: [%{text: "ping"}]}, opts)

    # The synchronous follow-up already sent the status. The stream must close
    # there, before it can read a later delta or reach the idle timeout.
    send(self(), {:a2a, id, {:delta, "after interruption"}})

    sub_frames =
      Handler.responses(subscribed, Keyword.put(opts, :stream_timeout, 500)) |> Enum.to_list()

    assert [
             ^subscribed,
             %{"statusUpdate" => %{"status" => %{"state" => "TASK_STATE_AUTH_REQUIRED"}}}
           ] = sub_frames

    assert_received {:a2a, ^id, {:delta, "after interruption"}}
    assert :sys.get_state(pid).tasks[id].watchers == %{}
  end
end
