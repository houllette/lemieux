defmodule Lemieux.IxwayReceiptTest do
  use ExUnit.Case, async: true

  alias Lemieux.Conversation
  alias Lemieux.Ixway
  alias Lemieux.Ixway.Receipt
  alias Lemieux.Provider
  alias Lemieux.Request
  alias Lemieux.Session
  alias LemieuxTest.HTTPFixture
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir

  @request_id "req_123"
  @receipt_path "/v1/ixway/requests/#{@request_id}"
  @receipt_token "private-receipt-token"
  @key "private-gateway-key"
  @catalog_source "llm_db 0.12.0 openai/gpt-5.6-sol #{String.duplicate("a", 64)}"

  @estimate %{
    "state" => "estimated",
    "amount" => "0.10",
    "currency" => "USD",
    "basis" => "api_catalog_token_equivalent",
    "billed" => false,
    "reference_provider" => "openai",
    "reference_source" => @catalog_source,
    "excludes" => []
  }

  test "absent receipt metadata is silent, partial metadata is reported without credentials" do
    connection = Ixway.new(endpoint: "http://127.0.0.1")
    context = %{request_id: @request_id, route_result_sink: self()}

    headers =
      Receipt.headers([{"X-Ixway-Request-Id", [@request_id, "other"]}, {"Authorization", @key}])

    assert headers == %{"x-ixway-request-id" => @request_id}
    assert :ok = Receipt.start(connection, headers, context)
    refute_received {:route_observation, _, _}

    for {key, value} <- [
          {"x-ixway-receipt-url", @receipt_path},
          {"x-ixway-receipt-token", @receipt_token}
        ] do
      assert :ok = Receipt.start(connection, Map.put(headers, key, value), context)

      assert_received {:route_observation, @request_id,
                       %{"data" => %{"reason" => "receipt_metadata_missing"}} = observation}

      refute inspect(observation) =~ @receipt_token
    end
  end

  test "a stopped task supervisor makes the receipt unavailable without losing the answer" do
    supervisor = start_supervised!(Task.Supervisor)
    stop_supervised!(Task.Supervisor)

    context = %{
      request_id: @request_id,
      route_result_sink: self(),
      route_task_supervisor: supervisor
    }

    headers = %{
      "x-ixway-request-id" => @request_id,
      "x-ixway-receipt-url" => @receipt_path,
      "x-ixway-receipt-token" => @receipt_token
    }

    assert :ok = Receipt.start(Ixway.new(endpoint: "http://127.0.0.1"), headers, context)

    assert_received {:route_observation, @request_id,
                     %{"data" => %{"reason" => "receipt_unavailable"}}}
  end

  test "malformed comparison fields cannot be presented as a catalog price" do
    for {key, invalid} <- [
          {"billed", true},
          {"amount", 1},
          {"reference_provider", 0},
          {"reference_source", []},
          {"excludes", false},
          {"state", "future"}
        ] do
      data = %{"api_equivalent" => Map.put(@estimate, key, invalid)}
      provider = server_provider([reply(200, data)])
      assert :ok = run(provider)

      assert_receive {:route_observation, "request-1",
                      %{"data" => %{"reason" => "invalid_estimate", "amount" => nil}}}
    end
  end

  test "a streamed answer completes before a pending receipt settles" do
    estimate =
      Map.merge(@estimate, %{
        "amount" => "13.38",
        "reason" => nil,
        "excludes" => ["subscription_fee", "api_tool_fees", "api_storage_fees"]
      })

    provider =
      server_provider(
        [reply(202, %{}, [{"retry-after", "0"}]), reply(200, %{"api_equivalent" => estimate})],
        adapter_options: [
          response_metadata: [
            headers: ~w(x-ixway-key x-ixway-receipt-url x-ixway-receipt-token),
            model_header: "x-ixway-receipt-token"
          ]
        ]
      )

    assert :ok = run(provider)
    assert_receive {:event, {:text_delta, "hello"}}
    assert_receive {:event, {:message, %{"ixway" => disclosure}}}
    assert disclosure["request_id"] == @request_id
    refute Map.has_key?(disclosure, "receipt_token")
    refute Map.has_key?(disclosure, "receipt_url")
    assert_receive {:event, {:usage, usage}}
    assert Lemieux.Usage.normalize(usage, "ixway:team/coding")["cost_usd"] == nil
    assert_receive {:event, {:done, :stop}}
    assert_receive {:event, {:response_metadata, metadata}}
    assert metadata.headers == %{}
    assert metadata.resolved_model == nil
    assert_receive {:receipt_request, @receipt_path, receipt_headers}
    assert receipt_headers["x-ixway-key"] == @key
    assert receipt_headers["x-ixway-receipt-token"] == @receipt_token
    assert_receive {:receipt_request, @receipt_path, _headers}
    assert_receive {:route_observation, "request-1", %{"data" => settled} = observation}
    assert observation["kind"] == "ixway_api_equivalent"
    assert settled["amount"] == "13.38"
    assert settled["reference_provider"] == "openai"
    assert settled["reference_source"] == @catalog_source
    assert settled["excludes"] == estimate["excludes"]

    {conversation, []} =
      Conversation.event(Conversation.new(), {
        :route_observation,
        Map.put(observation, "request_id", "request-1")
      })

    assert Conversation.status(conversation) =~ "estimated cost: $13.38"
    assert Conversation.context_report(conversation) =~ "openai / #{@catalog_source}"
    assert Conversation.context_report(conversation) =~ "subscription fee"
    assert Conversation.context_report(conversation) =~ "current catalog rates"

    visible = inspect([disclosure, usage, observation, metadata])
    refute visible =~ @key
    refute visible =~ @receipt_token
  end

  # Hold the lookup itself until the answer has finished. A missing comparison
  # can only be asserted after the task has processed the response.
  for {name, payload} <- [{"empty", %{}}, {"cost only", %{"cost" => %{"amount" => "2.00"}}}] do
    test "a pending receipt (#{name}) neither holds the answer open nor reports a comparison" do
      provider = server_provider([reply(200, unquote(Macro.escape(payload)))], receipt_gate: true)
      supervisor = start_supervised!(Task.Supervisor)

      assert :ok = run(provider, supervisor)
      assert_receive {:event, {:done, :stop}}
      assert_receive {:receipt_request, @receipt_path, _headers}
      assert_receive {:receipt_gate, server}
      assert [lookup] = Task.Supervisor.children(supervisor)
      ref = Process.monitor(lookup)
      refute_received {:route_observation, _, _}
      send(server, :release_receipt)
      assert_receive {:DOWN, ^ref, :process, ^lookup, :normal}
      refute_received {:route_observation, _, _}
    end
  end

  test "a failed inference does not disclose receipt credentials through logs or events" do
    provider = server_provider([], stream_status: 503)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, reason} = run_and_wait(provider)
        refute inspect(reason) =~ @receipt_token
        refute inspect(reason) =~ @key
      end)

    refute log =~ @receipt_token
    refute log =~ @key
    assert_receive {:event, {:response_metadata, metadata}}
    refute inspect(metadata) =~ @receipt_token
    refute inspect(metadata) =~ @key
    refute_received {:receipt_request, _, _}
    refute_receive {:route_observation, _, _}, 100
  end

  test "an unknown estimate preserves the gateway reason" do
    unknown = %{
      "state" => "unknown",
      "amount" => nil,
      "currency" => "USD",
      "basis" => "api_catalog_token_equivalent",
      "billed" => false,
      "reference_provider" => nil,
      "reference_source" => nil,
      "reason" => "no_api_catalog_model",
      "excludes" => ["subscription_fee"]
    }

    provider = server_provider([reply(200, %{"api_equivalent" => unknown})])

    assert :ok = run(provider)
    assert_receive {:route_observation, "request-1", %{"data" => result} = observation}
    assert result["state"] == "unknown"
    assert result["amount"] == nil
    assert result["reason"] == "no_api_catalog_model"

    {conversation, []} =
      Conversation.event(Conversation.new(), {
        :route_observation,
        Map.put(observation, "request_id", "request-1")
      })

    assert Conversation.status(conversation) =~ "estimated cost: unknown (no_api_catalog_model)"
    assert Conversation.context_report(conversation) =~ "subscription fee"
  end

  test "404 and malformed amounts remain unknown" do
    missing = server_provider([reply(404, %{})])
    assert :ok = run(missing)

    assert_receive {:route_observation, "request-1",
                    %{"data" => %{"reason" => "receipt_not_found"}}}

    bad = %{@estimate | "amount" => "1e999999", "reference_source" => "openai/gpt-5.6-sol"}

    malformed = server_provider([reply(200, %{"api_equivalent" => bad})])
    assert :ok = run(malformed)

    assert_receive {:route_observation, "request-1",
                    %{"data" => %{"reason" => "invalid_estimate"}}}
  end

  test "a receipt with another origin or a query is refused without a request" do
    owner = self()

    other =
      HTTPFixture.url(fn path, headers, _body, _socket ->
        send(owner, {:receipt_request, path, headers})
        reply(200, %{})
      end)

    for url <- [
          other <> @receipt_path,
          @receipt_path <> "?key=test",
          "https://attacker.example" <> @receipt_path
        ] do
      assert :ok = run_and_wait(server_provider([], receipt_url: url))

      assert_receive {:route_observation, "request-1",
                      %{"data" => %{"reason" => "invalid_receipt_url"}}}

      refute_received {:receipt_request, _, _}
    end
  end

  test "a receipt redirect is not followed" do
    provider =
      server_provider([reply(302, %{}, [{"location", "https://attacker.example"}])])

    assert :ok = run(provider)

    assert_receive {:route_observation, "request-1",
                    %{"data" => %{"reason" => "receipt_http_302"}}}
  end

  test "a receipt that echoes a credential cannot put it in a visible comparison" do
    echoed = %{@estimate | "amount" => "13.38", "reference_source" => "catalog/#{@receipt_token}"}

    provider = server_provider([reply(200, %{"api_equivalent" => echoed})])

    assert :ok = run(provider)
    assert_receive {:route_observation, "request-1", %{"data" => comparison} = observation}
    assert comparison["reason"] == "invalid_estimate"
    refute inspect(comparison) =~ @receipt_token
    refute inspect(comparison) =~ @key
    refute inspect(observation) =~ @receipt_token
  end

  test "a catalog source with a newline cannot enter a visible comparison" do
    unsafe = %{
      @estimate
      | "amount" => "0.01338",
        "reference_source" => @catalog_source <> "\nforged status"
    }

    provider = server_provider([reply(200, %{"api_equivalent" => unsafe})])

    assert :ok = run(provider)
    assert_receive {:route_observation, "request-1", %{"data" => comparison} = observation}
    assert comparison["reason"] == "invalid_estimate"
    refute inspect(observation) =~ "forged status"
  end

  test "pending receipts stop after a bounded number of attempts" do
    responses = for _ <- 1..3, do: reply(202, %{}, [{"retry-after", "0"}])
    provider = server_provider(responses)

    assert :ok = run_and_wait(provider)

    assert_receive {:route_observation, "request-1",
                    %{"data" => %{"reason" => "settlement_pending"}}}

    for _ <- 1..3, do: assert_receive({:receipt_request, @receipt_path, _headers})
    refute_received {:receipt_request, _, _}
  end

  test "unavailable and timed out receipts leave the comparison unknown" do
    unavailable = server_provider([reply(503, %{})])
    assert :ok = run(unavailable)

    assert_receive {:route_observation, "request-1",
                    %{"data" => %{"reason" => "receipt_http_503"}}}

    timed_out =
      server_provider([reply(200, %{"api_equivalent" => %{}})], receipt_delay_ms: 2_500)

    assert :ok = run(timed_out)

    assert_receive {:route_observation, "request-1",
                    %{"data" => %{"reason" => "receipt_timeout"}}}
  end

  test "session displays a comparison without changing usage, spending, or transcript", %{
    tmp_dir: dir
  } do
    equivalent =
      Map.merge(@estimate, %{
        "amount" => "13.38",
        "reference_source" => "openai/gpt-5.6-sol",
        "reason" => nil,
        "excludes" => ["subscription_fee", "api_tool_fees"]
      })

    provider =
      server_provider([
        reply(200, %{
          "api_equivalent" => equivalent,
          "cost" => %{"state" => "known", "amount" => "42.00", "currency" => "USD"}
        })
      ])

    session =
      SessionFixtures.start_with_provider(SessionFixtures.runtime(dir), provider,
        model: "ixway:team/coding",
        tools: []
      )

    id = SessionFixtures.begin_turn(session, "hello")

    assert_receive {:lemieux, ^id, {:finished, :stop}}

    assert_receive {:lemieux, ^id, {:route_observation, %{"data" => comparison} = observation}}

    assert comparison["amount"] == "13.38"
    snapshot = Session.snapshot(session)

    assert [%{"id" => request_id}] =
             for(entry <- snapshot.entries, entry.type == :request, do: entry.payload)

    assert is_binary(request_id) and request_id != id
    assert observation["request_id"] == request_id
    assert Session.budget(session).spent_usd == nil
    assert snapshot.usage.direct["cost_usd"] == nil

    transcript = dir |> Path.join("**/*.jsonl") |> Path.wildcard() |> Enum.map_join(&File.read!/1)
    assert transcript =~ "ixway:team/coding"
    refute transcript =~ @key
    refute transcript =~ @receipt_token
    refute transcript =~ "13.38"
    refute transcript =~ "api_equivalent"
  end

  test "a local cost cap still refuses an unpriced Ixway request before inference", %{
    tmp_dir: dir
  } do
    provider =
      Ixway.provider(
        Ixway.new(
          endpoint: "https://gateway.example",
          api_key: @key,
          models: [%{"id" => "team/coding", "ixway_ingress_dialects" => ["openai_chat"]}]
        )
      )

    session =
      SessionFixtures.start_with_provider(SessionFixtures.runtime(dir), provider,
        model: "ixway:team/coding",
        max_cost_usd: 1.0,
        tools: []
      )

    id = SessionFixtures.begin_turn(session, "hello")

    assert_receive {:lemieux, ^id, {:finished, {:budget, _}}}
    refute_receive {:lemieux, ^id, {:route_observation, _}}, 100
  end

  test "post-stream failure drains the ixway receipt token from the caller mailbox" do
    provider = server_provider([], stream_status: :unanswered)

    assert {:error, {:unanswered, "ixway:team/coding", :length}} = run(provider)
    refute_receive {_ref, :receipt, _headers}, 50

    {:messages, messages} = Process.info(self(), :messages)
    refute inspect(messages) =~ @receipt_token
  end

  defp run_and_wait(provider) do
    supervisor = start_supervised!(Task.Supervisor, id: make_ref())
    result = run(provider, supervisor)

    # start_child is synchronous. A lookup may already have finished by
    # the time we monitor it, but none can start after run/2 returns.
    for pid <- Task.Supervisor.children(supervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason} when reason in [:normal, :noproc]
    end

    result
  end

  defp run(provider, supervisor \\ nil) do
    Provider.run(
      provider,
      Request.new("ixway:team/coding",
        context: %{
          request_id: "request-1",
          route_result_sink: self(),
          route_task_supervisor: supervisor
        },
        entries: [Lemieux.Entry.new(:user, %{"text" => "hello"}, seq: 1)]
      ),
      &send(self(), {:event, &1})
    )
  end

  defp server_provider(responses, opts \\ []) do
    parent = self()

    endpoint =
      HTTPFixture.url(
        fn path, headers, _body, socket ->
          case path do
            "/v1/chat/completions" ->
              send_stream(socket, Keyword.get(opts, :receipt_url, @receipt_path), opts)
              :sent

            _receipt_path ->
              send(parent, {:receipt_request, path, headers})
              receipt_gate(opts, parent)
              Process.sleep(Keyword.get(opts, :receipt_delay_ms, 0))
              index = Process.get(:receipt_index, 0)
              Process.put(:receipt_index, index + 1)
              Enum.at(responses, index, reply(500, %{}))
          end
        end,
        # Inference plus the expected lookups and a spare slot to observe an extra request.
        requests: length(responses) + 2
      )

    connection =
      Ixway.new(
        endpoint: endpoint,
        api_key: @key,
        models: [%{"id" => "team/coding", "ixway_ingress_dialects" => ["openai_chat"]}]
      )

    adapter_options = Keyword.get(opts, :adapter_options, [])

    Ixway.provider(connection, Keyword.merge([max_retries: 0], adapter_options))
  end

  defp send_stream(socket, receipt_url, opts) do
    {status, content_type, body} = stream_response(opts[:stream_status])

    :gen_tcp.send(socket, [
      "HTTP/1.1 #{status}\r\ncontent-type: #{content_type}\r\n",
      "x-ixway-request-id: #{@request_id}\r\n",
      "x-ixway-receipt-url: #{receipt_url}\r\n",
      "x-ixway-receipt-token: #{@receipt_token}\r\n",
      "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n",
      body
    ])
  end

  defp stream_response(503) do
    {"503 Service Unavailable", "application/json",
     JSON.encode!(%{error: %{message: "unavailable"}})}
  end

  defp stream_response(:unanswered) do
    sse([%{choices: [%{index: 0, delta: %{}, finish_reason: "length"}]}])
  end

  defp stream_response(nil) do
    sse([
      %{choices: [%{index: 0, delta: %{content: "hello"}, finish_reason: nil}]},
      %{
        choices: [%{index: 0, delta: %{}, finish_reason: "stop"}],
        usage: %{prompt_tokens: 12, completion_tokens: 3}
      }
    ])
  end

  defp sse(events), do: {"200 OK", "text/event-stream", HTTPFixture.openai_sse(events)}

  defp reply(status, data, headers \\ []) do
    %{status: status, headers: headers, body: JSON.encode!(%{"data" => data})}
  end

  defp receipt_gate(opts, parent) do
    if opts[:receipt_gate] do
      send(parent, {:receipt_gate, self()})

      receive do
        :release_receipt -> :ok
      after
        60_000 -> exit(:receipt_not_released)
      end
    end
  end
end
