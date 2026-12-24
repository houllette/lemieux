# Offline interoperability runner. See docs/a2a.md for the pinned kit and setup.
defmodule Lemieux.A2AFixture do
  @moduledoc false

  alias Lemieux.A2A
  alias Lemieux.A2A.{GRPC, Handler, JSONRPC, Message, REST, Server, SSE}
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias LemieuxTest.HTTPAgent

  @sink "https://example.com/tck-push-webhook"
  @extension "urn:example:fixture:1"
  @variants ~w(--minimal --required-extension --unconfigured)
  @complete "Hello from TCK"

  def run([python, kit | args]) do
    root = Path.join(System.tmp_dir!(), "a2a-tck-" <> Lemieux.ID.generate())
    File.mkdir!(root)
    {:ok, runtime} = Lemieux.Supervisor.start_link(name: LemieuxA2ATCK)
    {:ok, fixture} = Agent.start_link(fn -> %{server: nil, principal: "smoke", hook: nil} end)

    try do
      target = if kit == :sdk, do: :sdk, else: Path.expand(kit)
      run(fixture, root, Path.expand(python), target, args)
    after
      Agent.stop(fixture)
      Supervisor.stop(runtime)
      File.rm_rf!(root)
    end
  end

  defp run(fixture, root, python, kit, args) do
    control = "/fixture/" <> Lemieux.ID.generate()
    started = DateTime.utc_now(:second)
    {public, signing} = signing(kit)

    url =
      HTTPAgent.start(fn
        "POST", ^control, body, _ ->
          hook = JSON.decode!(body)["hook"]
          Agent.update(fixture, &%{&1 | principal: Lemieux.ID.generate(), hook: hook})
          {200, %{}}

        verb, target, body, headers ->
          state = Agent.get(fixture, & &1)

          opts = [
            server: state.server,
            principal: identity(kit, state, headers),
            stream_timeout: 5_000,
            last_modified: started
          ]

          route(verb, target, body, headers, opts ++ signing)
      end)

    {port, url, authority, ca} = listener(url, python, kit)
    interfaces = [{:jsonrpc, url <> "/rpc"}, {:http_json, url <> "/rest"}, {:grpc, authority}]

    try do
      {:ok, server} = start(fixture, root, interfaces, args, security(kit))
      Agent.update(fixture, &%{&1 | server: server})

      try do
        if Enum.all?(@variants, &(&1 not in args)), do: smoke(interfaces, ca)

        if kit == :sdk,
          do: sdk(python, url, public, ca),
          else: check(python, kit, url, control, args)
      after
        GenServer.stop(server)
      end
    after
      Port.command(port, "\n")

      receive do
        {^port, {:exit_status, 0}} -> :ok
      after
        5_000 -> Port.close(port)
      end
    end
  end

  # The TLS fixture accepts the same two synthetic principals over every
  # binding. The compatibility kit separately gets one identity per case.
  defp identity(:sdk, _, %{"authorization" => "Bearer fixture-owner"}), do: "owner"
  defp identity(:sdk, _, %{"authorization" => "Bearer fixture-other"}), do: "other"
  defp identity(:sdk, _, _), do: nil
  defp identity(_, state, _), do: state.principal

  defp security(:sdk) do
    # Only bearer validation is exercised. Clients get preissued fixture
    # tokens and never contact the placeholder issuer.
    flow = %{"tokenUrl" => "https://example.org/token", "scopes" => %{"tasks" => "Run tasks"}}
    scheme = %{"oauth2SecurityScheme" => %{"flows" => %{"clientCredentials" => flow}}}

    [
      security_schemes: %{"auth" => scheme},
      security_requirements: [%{"schemes" => %{"auth" => %{"list" => ["tasks"]}}}]
    ]
  end

  defp security(_), do: []

  defp signing(:sdk) do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    signer = fn payload -> :crypto.sign(:eddsa, :none, payload, [private, :ed25519]) end
    {Base.encode64(public), [sign_card: {%{"alg" => "EdDSA", "kid" => "elixir"}, signer}]}
  end

  defp signing(_), do: {nil, []}

  defp sdk(python, url, public, ca) do
    {output, 0} = System.cmd(python, ["scripts/a2a_sdk_smoke.py", url, public, ca])
    %{"card" => card, "public" => raw_key, "version" => version} = JSON.decode!(output)
    key = Base.decode64!(raw_key)

    verify = fn bytes, signature ->
      :crypto.verify(:eddsa, :none, bytes, signature, [key, :ed25519])
    end

    :ok = A2A.Signature.verify(card, %{"python" => %{alg: "EdDSA", verify: verify}})

    IO.puts(
      "Python SDK #{version} passed all bindings and verified signatures in both directions"
    )

    0
  end

  defp check(_python, _kit, _url, _control, ["--smoke-only"]), do: 0

  defp check(python, kit, url, control, args) do
    command = ["run_tck.py", "--sut-host", url, "--media-type-spec-version", "1.0.1"]

    {_, status} =
      System.cmd(python, command ++ (args -- @variants),
        cd: kit,
        stderr_to_stdout: true,
        into: IO.stream(),
        env: [
          {"PYTHONDONTWRITEBYTECODE", "1"},
          {"PYTEST_PLUGINS", "a2a_tck"},
          {"PYTHONPATH", Path.expand("scripts")},
          {"LMX_TCK_CONTROL", url <> control}
        ]
      )

    status
  end

  defp listener(url, python, kit) do
    port =
      Port.open(
        {:spawn_executable, python},
        [:binary, :exit_status, {:line, 8192}, args: ["scripts/a2a_tck.py", url, to_string(kit)]]
      )

    receive do
      {^port, {:data, {:eol, fields}}} when kit == :sdk ->
        %{"grpc" => grpc, "https" => https, "ca" => ca} = JSON.decode!(fields)
        {port, "https://127.0.0.1:#{https}", "https://127.0.0.1:#{grpc}", ca}

      {^port, {:data, {:eol, number}}} ->
        {port, url, "127.0.0.1:" <> String.trim(number), nil}

      {^port, {:exit_status, status}} ->
        raise "gRPC listener exited with #{status}"
    after
      10_000 -> raise "gRPC listener unavailable"
    end
  end

  defp start(fixture, root, interfaces, args, security) do
    capabilities =
      cond do
        "--minimal" in args ->
          [streaming: false]

        "--unconfigured" in args ->
          [extended_card: fn _, _ -> :error end]

        "--required-extension" in args ->
          [extensions: [%{"uri" => "urn:a2a:tck:required-extension", "required" => true}]]

        true ->
          [
            extensions: [%{"uri" => @extension}],
            push_target: fn _, url -> approve(fixture, url) end,
            extended_card: fn _, card -> {:ok, %{card | description: "Extended TCK agent"}} end
          ]
      end

    Server.start_link(
      [
        server_name: Server,
        supervisor: LemieuxA2ATCK,
        provider: Scripted.new(List.duplicate(&turn/1, 1200)),
        store: JSONL.new(root),
        cwd: root,
        model: "test:model",
        name: "Lemieux TCK",
        interfaces:
          if("--minimal" in args, do: interfaces ++ [{:distribution, node()}], else: interfaces),
        max_tasks: 1200,
        max_concurrency: 120,
        max_total_requests: 10_000,
        tools: [Lemieux.Tools.AskUser],
        output_modes: ["text/plain", "application/json"],
        prepare_message: fn msg, _ -> scenario(msg["messageId"]) end
      ] ++ capabilities ++ security
    )
  end

  # The kit uses a placeholder URL for CRUD. No delivery ever leaves loopback.
  defp approve(_, @sink), do: {:ok, fn _, _ -> :ok end}

  defp approve(fixture, url) do
    with ^url <- Agent.get(fixture, & &1.hook),
         %URI{scheme: "http", host: host, path: "/webhook", port: port, userinfo: nil}
         when host in ["127.0.0.1", "localhost"] <- URI.parse(url) do
      {:ok,
       fn headers, body ->
         Req.post("http://127.0.0.1:#{port}/webhook",
           headers: headers,
           body: body,
           redirect: false,
           retry: false,
           receive_timeout: 5_000
         )
       end}
    else
      _ -> :error
    end
  end

  defp smoke(interfaces, ca) do
    {:ok, card} = A2A.card(node())
    true = card.interfaces == interfaces

    task_ids =
      for {binding, address} <- interfaces do
        url = if binding == :grpc and is_nil(ca), do: "http://" <> address, else: address
        opts = [binding: binding, timeout: 5_000, error_format: :structured]

        opts = authenticate(url, ca, opts)

        {:error, %{reason: "TASK_NOT_FOUND"}} = A2A.task(url, "absent", opts)
        observer = fn [@extension] -> send(self(), :confirmed) end
        probe = [extensions: [@extension, "urn:unsupported"], on_extensions: observer] ++ opts
        {:ok, _} = A2A.extended_card(url, probe)
        confirmed!(binding)
        {:ok, %{state: :completed} = done} = A2A.ask(url, "hello", [stream: self()] ++ probe)
        confirmed!(binding)
        @complete = A2A.Task.text(done)
        id = "tck-input-required-smoke-#{binding}"

        {:ok, %{id: task, state: :input_required}} =
          A2A.ask(url, %{message_id: id, parts: [%{text: "ask"}]}, opts)

        {:ok, %{state: :input_required}} = A2A.task(url, task, opts)
        watcher = self()
        subscription = Task.async(fn -> A2A.subscribe(url, task, [stream: watcher] ++ opts) end)

        receive do
          {:a2a, ^task, {:status, %{state: :input_required}}} -> :ok
        after
          5_000 -> raise "no initial subscription snapshot from #{binding}"
        end

        {:ok, %{"tasks" => [_ | _]}} = A2A.list(url, %{}, opts)

        {:ok, config} =
          A2A.create_push_config(url, task, %{"id" => "config", "url" => @sink}, opts)

        {:ok, ^config} = A2A.push_config(url, task, "config", opts)
        {:ok, %{"configs" => [^config]}} = A2A.list_push_configs(url, task, %{}, opts)
        {:ok, %{}} = A2A.delete_push_config(url, task, "config", opts)
        {:ok, %{state: :canceled}} = A2A.cancel(url, task, opts)
        {:ok, %{state: :canceled}} = Task.await(subscription)
        IO.puts("All 11 client operations passed over #{binding}")
        replay(url, opts)
      end

    [_shared_task_id] = Enum.uniq(task_ids)
    IO.puts("Cross-binding replay returned one task")
  end

  defp authenticate(_url, nil, opts), do: opts

  defp authenticate(url, ca, opts) do
    # An HTTP/2 pool reconnects after a rejected handshake and may report
    # the deadline. Only the fixture CA changes for the successful handshake.
    IO.puts("Checking rejection of the untrusted #{opts[:binding]} certificate")
    {:error, %{kind: reason}} = A2A.task(url, "untrusted", Keyword.put(opts, :timeout, 1_500))
    true = reason == :transport or (opts[:binding] == :grpc and reason == :deadline)
    opts = Keyword.put(opts, :tls, cacerts: [Base.decode64!(ca)])
    expected = if opts[:binding] == :grpc, do: 16, else: 401
    {:error, %{status: ^expected}} = A2A.task(url, "missing-auth", opts)
    Keyword.put(opts, :auth, {:bearer, "fixture-owner"})
  end

  defp confirmed!(binding) do
    receive do
      :confirmed -> :ok
    after
      0 -> raise "no extension acknowledgement from #{binding}"
    end
  end

  defp replay(url, opts) do
    message = %{
      message_id: "cross-binding",
      parts: [%{text: "hi"}],
      extensions: [],
      metadata: %{"n" => 1}
    }

    {:ok, %{id: id, state: :completed}} = A2A.ask(url, message, opts)
    {:ok, %{id: ^id}} = A2A.task(url, id, opts)

    {:error, %{reason: "INVALID_PARAMS"}} =
      A2A.ask(url, %{message | parts: [%{text: "changed"}]}, opts)

    if opts[:auth] do
      other = Keyword.put(opts, :auth, {:bearer, "fixture-other"})
      {:error, %{reason: "TASK_NOT_FOUND"}} = A2A.task(url, id, other)
      {:error, %{reason: "TASK_NOT_FOUND"}} = A2A.cancel(url, id, other)
      {:ok, %{"tasks" => []}} = A2A.list(url, %{}, other)
    end

    id
  end

  defp scenario("tck-input-required" <> _), do: {:prompt, "question"}

  defp scenario("tck-message-response" <> _),
    do: {:message, Message.agent("Direct message response")}

  defp scenario("tck-reject-task" <> _), do: {:reject, "rejected"}
  defp scenario("tck-artifact-text" <> _), do: {:prompt, "Generated text content"}

  defp scenario("tck-artifact-data" <> _),
    do: artifact(%{"data" => %{"key" => "value", "count" => 42}})

  defp scenario("tck-artifact-file-url" <> _),
    do: file(%{"url" => "https://example.com/output.txt"})

  defp scenario("tck-artifact-file" <> _), do: file(%{"raw" => Base.encode64("example")})
  defp scenario("tck-stream-artifact-file" <> _), do: scenario("tck-artifact-file")
  defp scenario("tck-stream-artifact-chunked" <> _), do: {:prompt, "chunks"}
  defp scenario("tck-stream-artifact-text" <> _), do: {:prompt, "Streamed text content"}
  defp scenario("tck-stream-001" <> _), do: {:prompt, "Stream hello from TCK"}
  defp scenario("tck-stream-003" <> _), do: {:prompt, "Stream task lifecycle"}
  defp scenario("tck-stream-ordering-001" <> _), do: {:prompt, "Ordered output"}
  defp scenario("test-resubscribe-message-id" <> _), do: {:prompt, "wait"}
  defp scenario(_), do: {:prompt, @complete}

  defp file(part),
    do: artifact(Map.merge(part, %{"filename" => "output.txt", "mediaType" => "text/plain"}))

  defp artifact(part),
    do: {:prompt, "render", fn _ -> [%{"artifactId" => "result", "parts" => [part]}] end}

  defp turn(req) do
    case List.last(req.entries) do
      %{type: :user, payload: %{"text" => text}} ->
        answer(text)

      %{payload: %{"name" => "ask_user", "output" => "TCK history message " <> _}} ->
        answer("question")

      _ ->
        Scripted.complete(@complete)
    end
  end

  defp answer("question"),
    do:
      Scripted.tool_call(Lemieux.ID.generate(), "ask_user", %{
        "question" => "Continue?",
        "options" => [%{"label" => "yes"}, %{"label" => "no"}]
      })

  defp answer("chunks"), do: Scripted.complete("", fragments: ["chunk-1 ", "chunk-2"])
  defp answer("wait"), do: Scripted.delayed(20_000, Scripted.complete(@complete))
  defp answer(text), do: Scripted.complete(text)

  defp route("GET", "/.well-known/agent-card.json", _, headers, opts),
    do: REST.discovery(headers, opts)

  defp route("POST", path, body, headers, opts) when path in ["/rpc", "/rpc/"] do
    case Handler.http(body, headers, opts) do
      {200, %{"content-type" => "text/event-stream"} = fields, %{"id" => id, "result" => first}} ->
        {:chunked, fields,
         Stream.map(Handler.responses(first, opts), &SSE.frame(JSONRPC.reply(id, &1)))}

      response ->
        response
    end
  end

  defp route(verb, "/rest" <> target, body, headers, opts) do
    case REST.dispatch(verb, target, body, headers, opts) do
      {200, %{"content-type" => "text/event-stream"} = fields, first} ->
        {:chunked, fields, Stream.map(Handler.responses(first, opts), &SSE.frame/1)}

      response ->
        response
    end
  end

  defp route("POST", "/grpc/" <> method, body, headers, opts) do
    {:ok, op} = JSONRPC.from_method(method)

    case GRPC.handle(method, body, headers, Keyword.put(opts, :return_metadata, true)) do
      {:ok, bytes, metadata} ->
        fields = Map.put(metadata, "content-type", "application/octet-stream")

        {:chunked, fields, grpc_frames(op, bytes, opts)}

      {:error, status} ->
        {:ok, data} = GRPC.encode_status(status)
        {400, %{status: Base.encode64(data)}}
    end
  end

  defp route(_, _, _, _, _), do: {404, %{}}

  defp grpc_frames(op, bytes, opts) do
    if Handler.stream?(op) do
      {:ok, first} = GRPC.decode(op, :output, bytes)

      Stream.map(Handler.responses(first, opts), fn resp ->
        {:ok, data} = GRPC.encode(op, :output, resp)
        GRPC.frame(data)
      end)
    else
      [GRPC.frame(bytes)]
    end
  end
end
