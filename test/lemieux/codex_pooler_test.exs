defmodule Lemieux.CodexPoolerTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.{Config, Options, ProviderMux, Routes, Runtime, TUI}
  alias Lemieux.Clock.Manual
  alias Lemieux.{CodexPooler, Entry, Provider, Request, Session, Store, Usage}
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.Tools.Read
  alias LemieuxTest.HTTPFixture
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @model "codex_pooler:pool-model"
  @models [
    %{"id" => "pool-model", "supports_tools" => true, "context_length" => 234_567},
    %{"id" => "plain", "supports_tools" => false, "supports_reasoning" => false},
    %{"id" => "offline", "supports_streaming" => false}
  ]

  test "lmx discovers the key's models alongside existing providers without changing the startup route",
       %{tmp_dir: dir} do
    url = server(catalog(@models))

    path =
      config(dir, url, %{"ixway" => %{"enabled" => true, "endpoint" => "https://gateway.example"}})

    assert {:ok, options} = Options.parse(["--config", path])
    assert options.model == "ixway:@default"
    assert {:ok, routes} = Routes.register(options, [])
    assert Routes.names(routes) == ["ixway", "codex_pooler"]
    assert {Lemieux.Ixway, _} = options |> Runtime.provider(routes) |> Adapter.route()
    refute Map.has_key?(Config.api_keys(options.config), "codex_pooler")
    refute Map.has_key?(Config.provider_base_urls(options.config), "codex_pooler")

    tui = Runtime.tui_provider(options, routes)
    assert {:ok, mux} = Runtime.discover_tui_provider(tui, @model)
    assert_receive {:wire, "/prefix/v1/models", %{"authorization" => "Bearer pool-key"}, ""}

    assert Provider.available_models(mux, provider: "codex_pooler") == [
             @model,
             "codex_pooler:plain"
           ]

    assert Provider.available_models(mux, provider: :codex_pooler, require: [tools: true]) == [
             @model
           ]

    assert Provider.context_window(mux, @model) == 234_567
    assert Provider.context_window(mux, "codex_pooler:plain") == nil
    assert :ok = Provider.validate_model(mux, @model, [Read])
    assert {:error, _} = Provider.validate_model(mux, "codex_pooler:plain", [Read])
    assert {:error, _} = Provider.validate_model(mux, "codex_pooler:offline", [])
    assert {:error, _} = Provider.validate_model(mux, "codex_pooler:missing", [])
    assert {:ok, _, @model} = ProviderMux.prepare(mux, @model)
    refute inspect(ProviderMux.child(mux, @model)) =~ "pool-key"
  end

  test "a configured model passes the terminal host's early check before route registration", %{
    tmp_dir: dir
  } do
    path = config(dir, "https://pool.example")
    # Stop at the first callback after argument validation, before mounting a screen.
    opts = [cwd: dir, updates: fn options -> throw({:validated, options.model}) end]
    args = ["--config", path, "--model", @model]
    assert catch_throw(TUI.main(args, opts)) == {:validated, @model}
  end

  test "the picker reuses a single discovery even when starting on another provider", %{
    tmp_dir: dir
  } do
    url = server(catalog(@models))
    path = config(dir, url)
    {:ok, options} = Options.parse(["--config", path, "--model", "openai:gpt-4o"])
    mux = Runtime.tui_provider(options)
    assert @model in Provider.available_models(mux, provider: "codex_pooler")
    assert @model in Provider.available_models(mux, provider: "codex_pooler")
    assert :ok = Provider.validate_model(mux, @model, [Read])
    assert Provider.context_window(mux, @model) == 234_567
  end

  test "an unavailable pool cannot block a different provider or take its credentials", %{
    tmp_dir: dir
  } do
    path = config(dir, server(%{status: 403, body: "{}"}))
    {:ok, options} = Options.parse(["--config", path, "--model", "openai:gpt-4o"])
    mux = Runtime.tui_provider(options)
    assert :ok = Provider.validate_model(mux, "openai:gpt-4o", [Read])
    assert [] == Provider.available_models(mux, provider: "codex_pooler")
    assert {:error, _} = Provider.validate_model(mux, @model, [])
  end

  test "the sole route streams stateless Responses and replays tool outputs with isolated credentials",
       %{
         tmp_dir: dir
       } do
    url = server(catalog([hd(@models)]), 4)
    path = config(dir, url)
    assert {:ok, options} = Options.parse(["--config", path, "--router", "codex_pooler"])
    assert options.model == "codex_pooler:@default"
    assert {:ok, provider, @model} = Adapter.prepare(Runtime.provider(options), options.model)
    assert_receive {:wire, "/prefix/v1/models", _, ""}
    assert Provider.available_models(provider, provider: "openai") == []
    assert {:error, _} = Provider.validate_model(provider, "openai:pool-model", [])
    assert Provider.estimate_cost(provider, Request.new(@model)) == nil

    %{runtime: runtime, store: store} = LemieuxTest.SessionFixtures.runtime(dir)
    File.write!(Path.join(dir, "fixture"), "test value")

    assert {:ok, session} =
             Lemieux.start_session(
               supervisor: runtime,
               cwd: dir,
               store: store,
               provider: provider,
               model: @model,
               tools: [Read],
               max_requests: 2,
               provider_retry: false,
               params: [
                 api_key: "wrong",
                 base_url: "http://127.0.0.1:1",
                 req_http_options: [headers: [{"x-wrong", "wrong"}]],
                 provider_options: [store: true, previous_response_id: "wrong"],
                 reasoning_effort: "low"
               ]
             )

    assert {:ok, %{stop_reason: :stop, text: "ok"}} = Session.await(session, "Read the fixture.")
    assert_receive {:wire, "/prefix/v1/responses", %{"authorization" => "Bearer pool-key"}, first}
    assert_receive {:wire, "/prefix/v1/responses", headers, raw}
    assert headers["authorization"] == "Bearer pool-key"
    refute headers["chatgpt-account-id"]
    refute headers["x-wrong"]
    body = JSON.decode!(raw)
    assert %{"model" => "pool-model", "stream" => true, "store" => false} = body
    assert body["reasoning"]["effort"] == "low"
    assert [%{"type" => "function", "name" => "read"}] = body["tools"]

    output = Enum.find(body["input"], &(&1["type"] == "function_call_output"))
    assert output["call_id"] == "call_1"
    assert output["output"] =~ "test value"
    assert "lemieux-" <> _ = body["prompt_cache_key"]
    assert body["prompt_cache_key"] == JSON.decode!(first)["prompt_cache_key"]
    refute Map.has_key?(body, "previous_response_id")
    refute raw =~ Session.id(session)

    assert {:ok, entries} = Store.read(store, Session.id(session))

    assert [first_usage, second_usage] =
             for(%{type: :assistant, usage: usage} <- entries, do: usage)

    for usage <- [first_usage, second_usage] do
      assert %{"input_tokens" => 10, "output_tokens" => 2, "model" => @model, "cost_usd" => nil} =
               usage
    end

    transcript = JSON.encode!(Enum.map(entries, & &1.payload))
    refute transcript =~ "pool-key"
    refute transcript =~ url
  end

  test "uses key-scoped native metadata for faster service without changing the Responses endpoint" do
    id = "gpt-6.3-astra"
    spec = "codex_pooler:" <> id

    native = [
      %{slug: id, service_tiers: [%{id: "ultrafast"}], additional_speed_tiers: ["fast"]},
      %{slug: "not-listed", service_tiers: ["priority"]}
    ]

    url = server(catalog(@models ++ [%{"id" => id}]), 5, native: native, reply: answer())
    assert {:ok, provider, ^spec} = prepare(url, spec)
    assert_receive {:wire, "/prefix/v1/models", %{"authorization" => "Bearer pool-key"}, ""}

    assert_receive {:wire, "/prefix/backend-api/codex/models",
                    %{"authorization" => "Bearer pool-key"}, ""}

    assert Provider.fast_modes(provider, spec) == ["fast", "ultrafast"]
    assert Provider.fast_modes(provider, @model) == []
    assert "codex_pooler:not-listed" not in Provider.available_models(provider)
    refute "persistent" in Provider.reasoning_efforts(provider, spec)

    for {params, tier} <- [
          {[priority: "fast"], "priority"},
          {[fast_mode: "ultrafast"], "ultrafast"},
          {[priority: "standard"], "default"}
        ] do
      assert :ok = request(provider, spec, params)
      assert_receive {:wire, "/prefix/v1/responses", _, body}
      assert %{"model" => ^id, "service_tier" => ^tier, "store" => false} = JSON.decode!(body)
    end

    assert {:error, {:reasoning_effort_unsupported, ^spec, "persistent", _}} =
             request(provider, spec, reasoning_effort: "persistent")
  end

  test "a failed Astra handoff replays one ordinary clock call and the original cutoff", %{
    tmp_dir: dir
  } do
    now = 1_900_000_000_000
    clock = start_supervised!({Manual, now: now})
    %{runtime: runtime, store: store} = SessionFixtures.runtime(dir)
    path = config(dir, interrupted_clock_server())

    base = [
      "run",
      "--config",
      path,
      "--bare",
      "--no-delegate",
      "--no-sandbox",
      "--output-format",
      "json"
    ]

    spec = "codex_pooler:gpt-6.3-astra"
    host = [cwd: dir, supervisor: runtime, store: store, clock: clock, provider_retry: false]

    first =
      LemieuxTest.CLI.lmx(
        base ++ ["--model", spec, "--max-requests", "3", "--time-limit", "90s", "Check UTC."],
        [reasoning_effort: "low"] ++ host
      )

    assert first.status == {:error, 6}
    assert %{"session_id" => id} = JSON.decode!(first.stdout)
    assert_receive {:wire, "/prefix/v1/responses", _, initial}
    assert_receive {:wire, "/prefix/v1/responses", _, interrupted}

    Manual.advance(clock, 35_000)
    retried = LemieuxTest.CLI.lmx(base ++ ["--resume", id, "--retry"], host)
    assert retried.status == :ok
    assert %{"text" => "ok", "session_id" => ^id} = JSON.decode!(retried.stdout)
    assert_receive {:wire, "/prefix/v1/responses", _, resumed}

    cutoff = DateTime.to_iso8601(DateTime.from_unix!(now + 90_000, :millisecond))

    for raw <- [initial, interrupted, resumed] do
      body = JSON.decode!(raw)
      assert %{"model" => "gpt-6.3-astra", "store" => false, "stream" => true} = body
      assert get_in(body, ["reasoning", "effort"]) == "low"
      assert raw =~ cutoff
      refute get_in(body, ["reasoning", "experimental"])
      refute Map.has_key?(body, "previous_response_id")
      refute Enum.any?(body["tools"], &(&1["type"] == "clock"))
      assert [%{"type" => "function"}] = Enum.filter(body["tools"], &(&1["name"] == "curr_time"))
    end

    replay = JSON.decode!(resumed)["input"]
    assert replay == JSON.decode!(interrupted)["input"]

    assert [
             %{"name" => "curr_time", "call_id" => "call_1"},
             %{"type" => "function_call_output", "call_id" => "call_1", "output" => utc}
           ] =
             Enum.filter(replay, &(&1["type"] in ["function_call", "function_call_output"]))

    assert utc =~ DateTime.to_iso8601(DateTime.from_unix!(now, :millisecond))
    assert {:ok, entries} = Store.read(store, id)
    assert length(Enum.filter(entries, &(&1.type == :tool_result))) == 1
    assert length(Enum.filter(entries, &(&1.type == :request))) == 3
  end

  defp interrupted_clock_server do
    counter = :atomics.new(1, [])

    reply = fn ->
      case :atomics.add_get(counter, 1, 1) do
        1 -> tool_call("curr_time", %{})
        # Close the connection after reading the request, before sending headers.
        2 -> :sent
        _ -> answer()
      end
    end

    server(catalog([%{"id" => "gpt-6.3-astra", "context_length" => 200_000}]), 12, reply: reply)
  end

  test "a time limit cannot enable native persistent reasoning on Pooler", %{tmp_dir: dir} do
    spec = "codex_pooler:gpt-6.3-astra"
    path = config(dir, server(catalog([%{"id" => "gpt-6.3-astra"}]), 4, reply: answer()))
    config = path |> File.read!() |> JSON.decode!()

    File.write!(
      path,
      JSON.encode!(put_in(config, ["providers", "codex_pooler", "effort"], "persistent"))
    )

    %{runtime: runtime, store: store} = SessionFixtures.runtime(dir)

    result =
      LemieuxTest.CLI.lmx(
        ["run", "--bare", "--config", path, "--model", spec, "--time-limit", "15m", "hello"],
        cwd: dir,
        store: store,
        supervisor: runtime,
        provider_retry: false
      )

    assert match?({:error, _}, result.status)
    assert result.stderr =~ "persistent"
    refute_receive {:wire, "/prefix/v1/responses", _, _}, 50
  end

  test "a pool without the native catalog keeps ordinary service available" do
    spec = "codex_pooler:gpt-6.3-astra"
    url = server(catalog([%{"id" => "gpt-6.3-astra"}]), 3, reply: answer())
    assert {:ok, provider, ^spec} = prepare(url, spec)
    assert Provider.fast_modes(provider, spec) == []

    assert {:error, {:priority_unsupported, ^spec, "ultrafast", ["standard"]}} =
             request(provider, spec, priority: "ultrafast")

    assert :ok = request(provider, spec, [])
    assert_receive {:wire, "/prefix/v1/responses", _, body}
    refute Map.has_key?(JSON.decode!(body), "service_tier")
  end

  test "reports a standard API comparison at the long-context tariff without a budget reservation",
       %{tmp_dir: dir} do
    spec = "codex_pooler:gpt-6.3-astra"

    usage = %{
      input_tokens: 300_001,
      input_tokens_details: %{cached_tokens: 250_000},
      output_tokens: 200,
      output_tokens_details: %{reasoning_tokens: 100}
    }

    url = server(catalog([%{"id" => "gpt-6.3-astra"}]), 3, reply: answer(usage))
    assert {:ok, provider, ^spec} = prepare(url, spec)
    assert Provider.reservation(provider, Request.new(spec)) == nil

    %{runtime: runtime, store: store} = LemieuxTest.SessionFixtures.runtime(dir)

    assert {:ok, session} =
             Lemieux.start_session(
               supervisor: runtime,
               cwd: dir,
               store: store,
               provider: provider,
               model: spec,
               tools: [],
               provider_retry: false
             )

    assert {:ok, %{text: "ok"}} = Session.await(session, "Hello")
    assert {:ok, entries} = Store.read(store, Session.id(session))
    assert [usage] = for(%{type: :assistant, usage: usage} <- entries, do: usage)

    assert %{
             "model" => ^spec,
             "cache_read_tokens" => 250_000,
             "cost_basis" => "api_equivalent",
             "cost_reference" => "openai:gpt-6.3-astra"
           } = usage

    # (50,001 uncached × $16 + 250,000 cached × $0.8 + 200 output × $60) / 1M.
    assert_in_delta usage["cost_usd"], 1.012016, 1.0e-9
  end

  test "keeps reported zero and nonzero costs, and does not price incomplete usage" do
    spec = "codex_pooler:gpt-6.3-astra"

    for {wire_usage, expected} <- [
          {%{input_tokens: 10, output_tokens: 2, cost: 0}, 0},
          {%{input_tokens: 10, output_tokens: 2, cost_usd: 0.12}, 0.12},
          {%{input_tokens: 10}, nil},
          {%{input_tokens: 10, output_tokens: 2, input_tokens_details: %{cache_write_tokens: 5}},
           nil}
        ] do
      url = server(catalog([%{"id" => "gpt-6.3-astra"}]), 3, reply: answer(wire_usage))
      assert {:ok, provider, ^spec} = prepare(url, spec)
      assert :ok = request(provider, spec, [])
      assert_receive {:event, {:usage, usage}}
      assert Usage.cost_usd(usage) == expected
      refute usage["cost_basis"]
    end
  end

  test "catalog failures stop selection without echoing keys, addresses or response bodies", %{
    tmp_dir: dir
  } do
    for response <- [
          catalog([]),
          catalog([%{"id" => "bad\nmodel"}]),
          %{status: 401, body: ~s({"error":"private-body"})}
        ] do
      url = server(response)
      path = config(dir, url)
      {:ok, options} = Options.parse(["--config", path, "--router", "codex_pooler"])
      assert {:error, reason} = Adapter.prepare(Runtime.provider(options), @model)
      message = Provider.Error.message(reason)
      assert message =~ "Codex Pooler"
      refute message =~ "pool-key"
      refute message =~ "private-body"
      refute message =~ url
    end
  end

  test "a multi-model pool asks for a choice and explain honors a pinned ID without exposing credentials",
       %{tmp_dir: dir} do
    models = [%{"id" => "gpt-6-luna", "supports_reasoning" => true}, %{"id" => "another"}]
    url = server(catalog(models), 4)
    path = config(dir, url)
    args = ["--config", path, "--router", "codex_pooler"]
    {:ok, options} = Options.parse(args)
    {:ok, provider} = Adapter.ready(Runtime.provider(options))
    assert {:error, reason} = Adapter.prepare(provider, options.model)
    assert Provider.Error.message(reason) =~ "--model codex_pooler:ID"
    assert "low" in Provider.reasoning_efforts(provider, "codex_pooler:gpt-6-luna")
    assert [] == Provider.reasoning_efforts(provider, "codex_pooler:another")

    settings = JSON.decode!(File.read!(path))
    pinned = put_in(settings, ["providers", "codex_pooler", "model"], "codex_pooler:another")
    File.write!(path, JSON.encode!(pinned))

    output =
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok = Lemieux.CLI.run(["explain" | args], cwd: dir)
      end)

    assert %{"diagnostics" => %{"route" => "codex_pooler", "model" => "codex_pooler:another"}} =
             JSON.decode!(output)

    refute output =~ url
    refute output =~ "pool-key"
  end

  test "requires a private key file and a clean /v1 endpoint", %{tmp_dir: dir} do
    path = config(dir, "https://pool.example")
    File.chmod!(path, 0o644)
    assert {:error, message} = Config.load(path)
    assert message =~ "600"
    File.chmod!(path, 0o600)

    for url <- [
          nil,
          "https://pool.example/backend-api/codex",
          "https://name:secret@pool.example/v1",
          "https://pool.example/v1?secret",
          "https://pool.example/v1#secret"
        ] do
      File.write!(path, JSON.encode!(%{"providers" => %{"codex_pooler" => %{"base_url" => url}}}))
      assert {:error, message} = Config.load(path)
      assert message =~ "providers.codex_pooler.base_url"
      refute message =~ "secret"
    end
  end

  defp config(dir, url, extra \\ %{}) do
    path = Path.join(dir, "config.json")

    providers = %{
      "openai" => %{"api_key" => "direct-key"},
      "codex_pooler" => %{"api_key" => "pool-key", "base_url" => url <> "/prefix/v1/"}
    }

    File.write!(path, JSON.encode!(Map.put(extra, "providers", providers)))
    File.chmod!(path, 0o600)
    path
  end

  defp catalog(models), do: %{status: 200, body: JSON.encode!(%{data: models})}

  defp prepare(url, spec) do
    Adapter.prepare(
      CodexPooler.provider(base_url: url <> "/prefix/v1", api_key: "pool-key"),
      spec
    )
  end

  defp request(provider, spec, params) do
    owner = self()
    request = Request.new(spec, params: params, entries: [Entry.new(:user, %{"text" => "hi"})])
    Provider.run(provider, request, &send(owner, {:event, &1}))
  end

  defp server(response, requests \\ 2, opts \\ []) do
    owner = self()
    native = opts[:native]
    reply = opts[:reply]

    HTTPFixture.url(
      fn path, headers, body, _socket ->
        send(owner, {:wire, path, headers, body})

        result =
          cond do
            path == "/prefix/v1/models" ->
              response

            path == "/prefix/backend-api/codex/models" and is_list(native) ->
              %{status: 200, body: JSON.encode!(%{models: native})}

            path == "/prefix/backend-api/codex/models" ->
              %{status: 404, body: "{}"}

            is_function(reply, 0) ->
              reply.()

            reply ->
              reply

            body =~ "function_call_output" ->
              answer()

            true ->
              tool_call()
          end

        fixture_response(result)
      end,
      requests: requests
    )
  end

  defp fixture_response(:sent), do: :sent
  defp fixture_response(result), do: Map.put_new(result, :headers, [])

  defp tool_call(name \\ "read", arguments \\ %{path: "fixture"}) do
    args = JSON.encode!(arguments)
    item = %{type: "function_call", id: "fc_1", call_id: "call_1", name: name, arguments: args}

    stream(
      [
        %{type: "response.output_item.added", output_index: 0, item: %{item | arguments: ""}},
        %{type: "response.function_call_arguments.delta", output_index: 0, delta: args},
        %{type: "response.output_item.done", output_index: 0, item: item}
      ],
      [item]
    )
  end

  defp answer(usage \\ default_usage()),
    do: stream([%{type: "response.output_text.delta", delta: "ok"}], [], usage)

  defp default_usage, do: %{input_tokens: 10, output_tokens: 2, total_tokens: 12}

  defp stream(deltas, output, usage \\ default_usage()) do
    events =
      deltas ++
        [
          %{
            type: "response.completed",
            response: %{
              id: "resp_1",
              status: "completed",
              output: output,
              usage: usage
            }
          }
        ]

    body = HTTPFixture.openai_sse(events, nil)
    %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}
  end
end
