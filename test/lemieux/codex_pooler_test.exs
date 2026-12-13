defmodule Lemieux.CodexPoolerTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.{Config, Options, ProviderMux, Routes, Runtime, TUI}
  alias Lemieux.{Provider, Request, Session, Store}
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.Tools.Read
  alias LemieuxTest.HTTPFixture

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
    url = server(catalog([hd(@models)]), 3)
    path = config(dir, url)
    assert {:ok, options} = Options.parse(["--config", path, "--router", "codex_pooler"])
    assert options.model == "codex_pooler:@default"
    assert {:ok, provider, @model} = Adapter.prepare(Runtime.provider(options), options.model)
    assert_receive {:wire, "/prefix/v1/models", _, ""}
    assert Provider.available_models(provider, provider: "openai") == []
    assert {:error, _} = Provider.validate_model(provider, "openai:pool-model", [])
    assert Provider.estimate_cost(provider, Request.new(@model)) == nil

    runtime = :"pool_test_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    File.write!(Path.join(dir, "fixture"), "test value")
    store = Store.JSONL.new(dir)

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
    url = server(catalog(models), 2)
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

  defp server(response, requests \\ 1) do
    owner = self()

    {url, listener, pid} =
      HTTPFixture.server(
        fn path, headers, body, _socket ->
          send(owner, {:wire, path, headers, body})

          cond do
            body == "" -> Map.put(response, :headers, [])
            body =~ "function_call_output" -> answer()
            true -> tool_call()
          end
        end,
        requests: requests
      )

    on_exit(fn ->
      :gen_tcp.close(listener)
      Process.exit(pid, :kill)
    end)

    url
  end

  defp tool_call do
    args = JSON.encode!(%{path: "fixture"})
    item = %{type: "function_call", id: "fc_1", call_id: "call_1", name: "read", arguments: args}

    stream(
      [
        %{type: "response.output_item.added", output_index: 0, item: %{item | arguments: ""}},
        %{type: "response.function_call_arguments.delta", output_index: 0, delta: args},
        %{type: "response.output_item.done", output_index: 0, item: item}
      ],
      [item]
    )
  end

  defp answer, do: stream([%{type: "response.output_text.delta", delta: "ok"}], [])

  defp stream(deltas, output) do
    events =
      deltas ++
        [
          %{
            type: "response.completed",
            response: %{
              id: "resp_1",
              status: "completed",
              output: output,
              usage: %{input_tokens: 10, output_tokens: 2, total_tokens: 12}
            }
          }
        ]

    body = Enum.map_join(events, "", &("data: " <> JSON.encode!(&1) <> "\n\n"))
    %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}
  end
end
