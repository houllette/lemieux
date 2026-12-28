defmodule Lemieux.Providers.PromptCacheTest do
  use ExUnit.Case, async: true

  alias Lemieux.Compaction.Price
  alias Lemieux.Entry
  alias Lemieux.Provider
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.Providers.ReqLLM.Pricing
  alias Lemieux.Providers.ReqLLM.PromptCache
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot
  alias ReqLLM.Providers.{Azure, FireworksAI, OpenAI, OpenRouter, XAI}

  @claude "anthropic:claude-haiku-4-5"
  defp turn(text), do: Entry.new(:user, %{"text" => text})

  defp build(spec, context, opts \\ [], mode \\ :auto) do
    request =
      Request.new(spec,
        entries: [turn("history"), turn("plan")],
        context: Map.merge(%{agent_id: "private-id", request_local_tail: 1}, context)
      )

    {:ok, model} = ReqLLM.model(spec)
    options = PromptCache.options(opts, model.provider)
    policy = PromptCache.policy(request, model, options, mode, nil, spec)
    {ctx, options} = PromptCache.apply_policy(policy, Adapter.context(request), options)
    {model, ctx, options}
  end

  defp encode(provider, {model, ctx, options}) do
    assert {:ok, req} =
             provider.attach_stream(
               model,
               ctx,
               Keyword.merge([api_key: "fixture"], options),
               ReqLLM.Finch
             )

    {req.headers, JSON.decode!(IO.iodata_to_binary(req.body))}
  end

  test "policy controls leave native behavior and scoped host opt-outs intact" do
    for scope <- [
          [anthropic_prompt_cache: false],
          %{"anthropic" => %{"anthropic_prompt_cache" => false}}
        ] do
      {_, _, options} = build(@claude, %{}, provider_options: scope)
      assert options[:anthropic_prompt_cache] == false
      refute options[:anthropic_cache_messages]
    end

    for mode <- [:provider_default, :off] do
      assert {_, _, []} = build(@claude, %{}, [], mode)
      assert {_, _, []} = build("openai:gpt-5", %{}, [], mode)
    end

    assert_raise ArgumentError, fn -> Adapter.new(prompt_caching: :always) end

    assert_raise ArgumentError, ~r/conflicting prompt cache/, fn ->
      build(@claude, %{},
        anthropic_prompt_cache: true,
        provider_options: [anthropic_prompt_cache: false]
      )
    end

    assert {_, _, []} = build("openai:gpt-5", %{agent_id: nil})

    for spec <- [@claude, "azure:claude-sonnet-4-5", "amazon_bedrock:amazon.nova-lite-v1:0"] do
      assert {_, _, []} = build(spec, %{single_use: true})
      assert {_, _, []} = build(spec, %{execution_kind: :auxiliary})
    end
  end

  test "Responses repeats the previous explicit lookup boundary as the plan moves" do
    spec = "openai:gpt-5.6-luna"
    {model, first, first_opts} = build(spec, %{})
    {_, cold} = encode(OpenAI, {model, first, first_opts})
    answer = Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => "OK"}]})

    request =
      Request.new(spec,
        entries: [turn("history"), answer, turn("continue"), turn("updated plan")],
        context: %{agent_id: "private-id", request_local_tail: 1}
      )

    policy = PromptCache.policy(request, model, [], :auto, nil, spec)
    {ctx, opts} = PromptCache.apply_policy(policy, Adapter.context(request), [])
    {_, warm} = encode(OpenAI, {model, ctx, opts})
    assert [old, _, latest, plan] = warm["input"]
    assert old == hd(cold["input"])
    assert JSON.encode!(old) =~ "prompt_cache_breakpoint"
    assert JSON.encode!(latest) =~ "prompt_cache_breakpoint"
    refute JSON.encode!(plan) =~ "prompt_cache_breakpoint"
    assert warm["prompt_cache_key"] == cold["prompt_cache_key"]
  end

  test "Responses explicit mode always has a durable marker unless suppressing writes" do
    spec = "openai:gpt-5.6"
    {_, body} = encode(OpenAI, build(spec, %{}))
    assert %{"mode" => "explicit"} = body["prompt_cache_options"]
    assert [history, plan] = body["input"]
    assert JSON.encode!(history) =~ "prompt_cache_breakpoint"
    refute JSON.encode!(plan) =~ "prompt_cache_breakpoint"

    for {context, mode} <- [{%{single_use: true}, :auto}, {%{}, :off}] do
      {_, body} = encode(OpenAI, build(spec, context, [], mode))
      assert %{"mode" => "explicit"} = body["prompt_cache_options"]
      refute JSON.encode!(body["input"]) =~ "prompt_cache_breakpoint"
      refute body["prompt_cache_key"]
    end

    {_, _, options} = build(spec, %{request_local_tail: 2})
    refute options[:prompt_cache_options]
    {_, _, options} = build("openai:gpt-5", %{})
    refute options[:prompt_cache_options]
  end

  test "OpenRouter only marks a fixed Claude path and respects explicit routing" do
    spec = "openrouter:anthropic/claude-haiku-4.5"
    {_, body} = encode(OpenRouter, build(spec, %{}))
    assert "lemieux-" <> _ = body["session_id"]
    assert [history, plan] = body["messages"]
    assert JSON.encode!(history) =~ "cache_control"
    refute JSON.encode!(plan) =~ "cache_control"

    for opts <- [
          [openrouter_models: ["other/model"]],
          [openrouter_provider: %{order: ["other"]}],
          [openrouter_transforms: ["middle-out"]]
        ] do
      {_, ctx, options} = build(spec, %{}, opts)
      refute options[:openrouter_session_id]
      refute inspect(ctx) =~ "cache_control"
    end

    {_, _, options} = build("openrouter:openai/gpt-5", %{})
    assert "lemieux-" <> _ = options[:openrouter_prompt_cache_key]
  end

  test "Nova inherits short explicit checkpoints and Azure keys require Responses" do
    {_, _, options} = build("amazon_bedrock:amazon.nova-lite-v1:0", %{})
    assert options[:prompt_cache]
    assert options[:cache_messages] == -2

    {_, _, options} =
      build("amazon_bedrock:amazon.nova-lite-v1:0", %{}, anthropic_prompt_cache: false)

    refute options[:prompt_cache]

    {_, body} =
      encode(
        Azure,
        build("azure:gpt-5", %{}, base_url: "https://fixture.invalid", deployment: "test")
      )

    assert "lemieux-" <> _ = body["prompt_cache_key"]
    {_, _, options} = build("azure:phi-4-mini", %{})
    refute options[:prompt_cache_key]
  end

  test "Fireworks keys are stable across resume, scoped to the agent and overridable" do
    spec = "fireworks_ai:accounts/fireworks/routers/glm-latest"
    {_, body} = encode(FireworksAI, build(spec, %{}))
    {_, child} = encode(FireworksAI, build(spec, %{agent_id: "child"}))
    {_, resumed} = encode(FireworksAI, build(spec, %{session_id: "root"}))
    assert "lemieux-" <> _ = body["prompt_cache_key"]
    assert resumed["prompt_cache_key"] == body["prompt_cache_key"]
    refute child["prompt_cache_key"] == body["prompt_cache_key"]
    {_, _, options} = build(spec, %{}, provider_options: [prompt_cache_key: "host"])
    assert options[:prompt_cache_key] == "host"
    {_, _, options} = build(spec, %{}, provider_options: [prompt_cache_key: false])
    refute Keyword.has_key?(options, :prompt_cache_key)
  end

  test "Grok gets a single conversation header and preserves host headers" do
    {headers, body} = encode(XAI, build("xai:grok-4", %{}))
    assert {"x-grok-conv-id", "lemieux-" <> _} = List.keyfind(headers, "x-grok-conv-id", 0)
    refute body["prompt_cache_key"]
    opts = [req_http_options: [headers: [{"X-Grok-Conv-ID", "host"}]]]
    assert {_, _, ^opts} = build("xai:grok-4", %{}, opts)
    assert {_, _, [base_url: _]} = build("xai:grok-4", %{}, base_url: "https://example.org")
  end

  test "provider-neutral snapshots never expose supplied affinity identifiers" do
    secret = "tenant-private"

    params = [
      prompt_cache_key: secret,
      provider_options: [
        openrouter: [openrouter_session_id: secret, openrouter_prompt_cache_key: secret]
      ],
      req_http_options: [headers: [{"X-Grok-Conv-ID", secret}]]
    ]

    snapshot = RequestSnapshot.build(Request.new(@claude, params: params))
    refute JSON.encode!(snapshot) =~ secret
  end

  test "image content identifies a prefix even though its forecast weight is constant" do
    image = fn bytes ->
      Entry.new(:user, %{
        "text" => "compare",
        "attachments" => [%{"kind" => "image", "data" => Base.encode64(bytes)}]
      })
    end

    request = Request.new(@claude, entries: [image.("first")])
    changed = %{request | entries: [image.("other")]}
    {:ok, model} = ReqLLM.model(@claude)
    policy = PromptCache.policy(request, model, [], :auto, nil, @claude)
    assert Request.input_bytes(request) == Request.input_bytes(changed)
    refute RequestSnapshot.prefix_digest(request) == RequestSnapshot.prefix_digest(changed)
    refute PromptCache.digest(policy, request) == PromptCache.digest(policy, changed)
  end

  test "new tokens pay full price and a cold reservation covers a rewrite" do
    provider = Adapter.new()

    request =
      Request.new(@claude,
        entries: [turn(String.duplicate("a", 400_000))],
        params: [max_tokens: 100]
      )

    {:ok, model} = ReqLLM.model(@claude)
    policy = PromptCache.policy(request, model, [], :auto, nil, @claude)
    receipt = PromptCache.receipt(policy, request)

    usage = %{
      "model" => @claude,
      "input_tokens" => 10_000,
      "cache_read_tokens" => 90_000,
      "output_tokens" => 10,
      "prompt_cache" => receipt
    }

    answer = Entry.new(:assistant, %{"content" => []}, usage: usage)
    short = %{request | entries: request.entries ++ [answer, turn("")]}
    long = %{request | entries: request.entries ++ [answer, turn(String.duplicate("x", 40_000))]}
    warm = Provider.estimate_cost(provider, short)
    assert Provider.estimate_cost(provider, long) - warm >= 0.01249
    reserved = Provider.reservation(provider, short)
    assert is_number(reserved) and reserved >= 0.125
    hourly = Provider.reservation(Adapter.new(anthropic_prompt_cache_ttl: "1h"), short)
    assert is_number(hourly) and hourly >= 0.2
    expired = %{answer | at: DateTime.add(answer.at, -301)}

    for altered <- [
          %{short | system: "changed"},
          %{short | entries: [turn("changed" <> String.duplicate("z", 400_000)), answer]},
          %{short | entries: request.entries ++ [expired]}
        ] do
      cost = Provider.estimate_cost(provider, altered)
      assert is_number(cost) and cost > warm * 3
    end

    uncached = Provider.estimate_cost(Adapter.new(base_url: "https://fixture.invalid"), short)
    assert is_number(uncached) and uncached > warm * 3

    assert Provider.reservation(provider, %{short | context: %{single_use: true}}) < 0.11
  end

  test "counterfactual cost includes both read savings and mixed lifetime write premiums" do
    {:ok, model} = ReqLLM.model(@claude)

    usage = %{
      "input_tokens" => 500,
      "output_tokens" => 0,
      "input_includes_cached" => false,
      "cache_read_tokens" => 9_000,
      "cache_write_tokens" => 500,
      "cache_write_tokens_by_ttl" => %{"5m" => 400, "1h" => 100},
      "cost_usd" => 0.0021,
      "pricing" => %{"status" => "priced"},
      "cache_reporting" => %{"read" => true, "write" => true}
    }

    assert Pricing.cache_savings(usage, model, [])["cache_savings_usd"] == 0.0079

    for patch <- [
          %{"cost_basis" => "api_equivalent"},
          %{"billing_usage_complete" => false},
          %{"pricing" => %{"status" => "list_rates"}},
          %{"cache_reporting" => %{}}
        ] do
      refute Pricing.cache_savings(Map.merge(usage, patch), model, [])["cache_savings_usd"]
    end
  end

  test "a rewrite premium can consume the savings of a price cliff" do
    band = %{up_to: 100, input_per_million: 1, output_per_million: 1}
    high = %{band | up_to: nil, input_per_million: 1.1}

    evaluate = fn low ->
      Price.evaluate(101, 95, 10, 1, %{@claude => [low, high]}, model: @claude)
    end

    assert {:compact, _} = evaluate.(band)
    assert :continue = evaluate.(Map.put(band, :cache_write_per_million, 1.25))
  end
end
