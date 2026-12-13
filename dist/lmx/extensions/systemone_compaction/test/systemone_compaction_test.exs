defmodule LemieuxSystemOneCompactionTest do
  use ExUnit.Case, async: true

  alias Lemieux.Entry
  alias Lemieux.Request
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias LemieuxSystemOneCompaction, as: SystemOneCompaction
  alias LemieuxTest.SystemOne, as: Test

  @moduletag :tmp_dir

  setup %{tmp_dir: path} do
    runtime = :"systemone_compaction_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Lemieux.Providers.Scripted.new([]),
        store: JSONL.new(path),
        model: "test:model",
        tools: [Lemieux.Tools.Read]
      )

    %{session: session, runtime: runtime, store: JSONL.new(path)}
  end

  test "extension installs applying compaction for a supplied ReqLLM client", %{session: session} do
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.01}})

    {:ok, harness} =
      Lemieux.Harness.assemble(Lemieux.Harness.new(tools: [Lemieux.Tools.Read]), [
        {SystemOneCompaction, client: client, preserve_recent_entries: 0}
      ])

    assert length(Keyword.get_values(harness.hooks, :prepare_next_turn)) == 1
    refute inspect(harness.applied) =~ "typesafe-test-key"
    {request, result} = request("read", String.duplicate("source line\n", 150))

    assert {:ok, projected} =
             Lemieux.Hooks.prepare_next_turn(harness.hooks, request, %{session: session})

    assert List.last(projected.entries).payload["output"] != result.payload["output"]
    assert List.last(projected.entries).payload["output"] =~ "rerun the tool"

    assert {:ok, %{value: %{"last_outcome" => "applied"}}} =
             Session.document(session, "systemone_compaction")

    Test.verify!(client)
    Test.close(client)
  end

  test "compaction can be explicitly disabled with a configured ReqLLM client" do
    client = Test.client()

    assert {:ok, harness} =
             Lemieux.Harness.assemble(Lemieux.Harness.new(), [
               {SystemOneCompaction, client: client, enabled: false}
             ])

    assert Keyword.get_values(harness.hooks || [], :prepare_next_turn) == []
    Test.close(client)
  end

  test "without a provider or client the extension installs no hook" do
    assert {:ok, harness} = Lemieux.Harness.assemble(Lemieux.Harness.new(), [SystemOneCompaction])
    assert harness.hooks == nil

    assert {:error, {SystemOneCompaction, "no System One provider is available"}} =
             Lemieux.Harness.assemble(Lemieux.Harness.new(), [
               {SystemOneCompaction, enabled: true}
             ])
  end

  test "the extension reads no environment variable for a key" do
    previous = System.get_env("JEV_API_KEY")
    System.put_env("JEV_API_KEY", "hosted-key-in-the-environment")

    on_exit(fn ->
      if previous,
        do: System.put_env("JEV_API_KEY", previous),
        else: System.delete_env("JEV_API_KEY")
    end)

    # Where a key comes from is the host's decision; the extension takes the
    # provider it is given and nothing else.
    assert SystemOneCompaction.client([]) == nil
    assert SystemOneCompaction.available?([]) == false
  end

  test "an option removed in the rename is refused with where its value goes, not ignored" do
    for {opts, named} <- [
          {[api_key: "hosted-key"], ":api_key was removed"},
          {[route: :ixway], ":route was removed"},
          {[ixway_endpoint: "http://localhost:4003", ixway_api_key: "k"],
           ":ixway_endpoint was removed"},
          {[client: nil, model: "decision-1"], ":model was removed"}
        ] do
      assert {:error, {SystemOneCompaction, message}} =
               Lemieux.Harness.assemble(Lemieux.Harness.new(), [{SystemOneCompaction, opts}])

      assert message =~ named
      assert message =~ "provider:"
      refute message =~ "hosted-key"
    end
  end

  test "a provider map needs only a name, a type, an address and a model" do
    minimal = %{
      name: "local",
      type: :endpoint,
      base_url: "http://127.0.0.1:11434",
      model: "clef-flash"
    }

    client = SystemOneCompaction.client(provider: minimal)
    assert client.base_url == "http://127.0.0.1:11434"
    assert client.api_key == nil
    assert client.default_model == "clef-flash"
    assert {:ok, opts} = SystemOneCompaction.init(provider: minimal)
    assert opts[:enabled] == true

    typesafe = %{
      name: "typesafe",
      type: :typesafe,
      base_url: "https://api.typesafe.ai",
      api_key: "k"
    }

    assert SystemOneCompaction.client(provider: typesafe).default_model == "jev-1.13.0"
  end

  test "an Ixway gateway is one more endpoint provider, and unusable without its key" do
    ixway = %{
      name: "ixway",
      type: :endpoint,
      base_url: "http://localhost:4003",
      api_key: "gateway-test-key",
      api_key_header: nil,
      headers: %{},
      model: "jev-local-1"
    }

    # Ixway goes through the generic endpoint provider, not TypeSafe's,
    # so a gateway and a declared provider share one code path.
    client = SystemOneCompaction.client(provider: ixway)
    assert client.base_url == "http://localhost:4003"
    assert client.api_key == "gateway-test-key"
    assert client.default_model == "jev-local-1"
    assert client.provider == :endpoint
    assert SystemOneCompaction.describe(provider: ixway)["provider"] == "ixway"

    missing = %{ixway | api_key: ""}
    assert SystemOneCompaction.client(provider: missing) == nil

    assert {:error, "no System One provider is available"} =
             SystemOneCompaction.init(provider: missing, enabled: true)
  end

  test "a declared provider builds an endpoint client for its URL, keyless when it has no key" do
    provider = %{
      name: "local",
      type: :endpoint,
      base_url: "http://127.0.0.1:8080/scorer",
      api_key: nil,
      headers: %{"X-Scorer-Tenant" => "team-a"},
      model: "jev-local-1"
    }

    client = SystemOneCompaction.client(provider: provider)
    assert client.provider == :endpoint
    assert client.base_url == "http://127.0.0.1:8080/scorer"
    assert client.api_key == nil
    assert client.default_model == "jev-local-1"
    assert client.headers["X-Scorer-Tenant"] == "team-a"
    assert SystemOneCompaction.describe(provider: provider)["provider"] == "local"

    # A service that wants the key in a header of its own gets it there, and
    # no bearer token.
    headed = Map.merge(provider, %{api_key: "private-header-key", api_key_header: "X-API-Key"})
    assert SystemOneCompaction.client(provider: headed).api_key == nil

    assert SystemOneCompaction.client(provider: headed).headers["X-API-Key"] ==
             "private-header-key"

    assert SystemOneCompaction.client(provider: headed).headers["X-Scorer-Tenant"] == "team-a"

    # The hosted service is the one provider with TypeSafe's client, default
    # model and published rates; a declared one is unpriced until told.
    hosted = %{provider | name: "typesafe", type: :typesafe, base_url: "https://api.typesafe.ai"}

    assert SystemOneCompaction.client(
             provider: %{hosted | api_key: "hosted-test-key", model: nil}
           ).default_model ==
             "jev-1.13.0"

    assert SystemOneCompaction.client(
             provider: %{hosted | api_key: "hosted-test-key", model: nil}
           ).provider ==
             :typesafe

    assert SystemOneCompaction.client(provider: %{hosted | api_key: nil}) == nil
    assert SystemOneCompaction.client(provider: %{provider | model: nil}) == nil

    assert SystemOneCompaction.client(provider: %{provider | base_url: "http://user:secret@host"}) ==
             nil

    assert {:error, "no System One provider is available"} =
             SystemOneCompaction.init(provider: %{provider | model: nil}, enabled: true)

    assert_raise ArgumentError, ~r/:provider must be a map/, fn ->
      SystemOneCompaction.hook(provider: %{name: "local"})
    end
  end

  test "a declared provider without a declared tariff is skipped under a dollar cap", %{
    runtime: runtime,
    store: store
  } do
    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Lemieux.Providers.Scripted.new([]),
        store: store,
        model: "test:model",
        max_cost_usd: 0.01,
        tools: [Lemieux.Tools.Read]
      )

    {request, _result} = request("read", String.duplicate("source line\n", 500))

    opts = [
      provider: %{
        name: "local",
        type: :endpoint,
        # Nothing listens here; a request would fail loudly rather than quietly.
        base_url: "http://127.0.0.1:9",
        api_key: nil,
        headers: %{},
        model: "jev-local-1"
      },
      preserve_recent_entries: 0,
      min_result_chars: 1,
      reservation_per_call_usd: 0.005
    ]

    assert {:ok, ^request} = SystemOneCompaction.prepare(request, %{session: session}, opts)
    assert {:ok, %{value: nil}} = Session.document(session, "systemone_compaction")
    assert Session.budget(session).spent_usd == 0
  end

  test "ReqLLM decisions elide old read results in the send view and persist for later turns", %{
    session: session
  } do
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.01}}, usage: %{input_tokens: 51, output_tokens: 1})
    {request, result} = request("read", String.duplicate("source line\n", 500))
    hook = SystemOneCompaction.hook(options(client))

    assert {:ok, projected} = hook.(request, %{session: session})
    assert length(projected.entries) == length(request.entries)
    assert List.last(projected.entries).payload["call_id"] == "call-1"
    assert List.last(projected.entries).payload["output"] =~ "rerun the tool"
    refute List.last(projected.entries).payload["output"] == result.payload["output"]
    assert result.payload["output"] == String.duplicate("source line\n", 500)

    assert {:ok, %{value: document}} = Session.document(session, "systemone_compaction")
    assert document["elisions"][result.id] =~ ~r/\A[0-9a-f]{64}\z/

    assert document["last_usage"] == %{
             "model" => "jev-latest",
             "input_tokens" => 51,
             "output_tokens" => 1
           }

    assert [%{"mode" => "apply", "candidates" => [candidate]} = evaluation] =
             document["evaluations"]

    assert evaluation["sdk_usage"] == document["last_usage"]
    assert candidate["entry_id"] == result.id
    assert candidate["keep_probability"] == 0.01
    assert candidate["estimated_saved_tokens"] > 1_000
    assert is_integer(document["last_latency_ms"]) and document["last_latency_ms"] >= 0

    assert {:ok, repeated} = hook.(request, %{session: session})

    assert List.last(repeated.entries).payload["output"] ==
             List.last(projected.entries).payload["output"]

    unavailable = %{request | tools: []}
    assert {:ok, ^unavailable} = hook.(unavailable, %{session: session})

    changed = %{
      request
      | entries:
          List.update_at(request.entries, 2, fn entry ->
            %{
              entry
              | payload: Map.put(entry.payload, "output", String.duplicate("changed\n", 500))
            }
          end)
    }

    assert {:ok, ^changed} = hook.(changed, %{session: session})

    assert [sdk_request] = Test.requests(client)
    sdk_body = IO.iodata_to_binary(sdk_request.body)
    assert sdk_body =~ "Find the implementation"
    refute sdk_body =~ "source line"
    refute inspect(document) =~ "typesafe-test-key"
    Test.verify!(client)
    Test.close(client)
  end

  test "shadow mode records reusable scores without changing the send view", %{session: session} do
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.02}}, usage: %{input_tokens: 23, output_tokens: 1})
    {request, result} = request("read", String.duplicate("source line\n", 500))
    hook = SystemOneCompaction.hook(Keyword.put(options(client), :mode, :shadow))

    assert {:ok, ^request} = hook.(request, %{session: session})
    assert {:ok, %{value: document}} = Session.document(session, "systemone_compaction")
    assert document["elisions"] == %{}
    assert document["last_outcome"] == "shadow"
    assert document["last_saved_tokens_estimate"] == 0
    assert [%{"mode" => "shadow", "candidates" => [candidate]}] = document["evaluations"]
    assert candidate["entry_id"] == result.id
    assert candidate["keep_probability"] == 0.02
    assert candidate["estimated_saved_tokens"] > 1_000
    assert document["last_hypothetical_saved_tokens"] > 1_000
    refute inspect(document) =~ "source line"

    assert {:ok, ^request} = hook.(request, %{session: session})
    assert length(Test.requests(client)) == 1
    Test.verify!(client)
    Test.close(client)
  end

  test "a later prompt reuses an applied elision without scoring its marker", %{session: session} do
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.01}})
    {request, _result} = request("read", String.duplicate("source line\n", 500))
    hook = SystemOneCompaction.hook(Keyword.put(options(client), :max_evaluations, 2))

    assert {:ok, first} = hook.(request, %{session: session})
    later = %{request | entries: request.entries ++ [Entry.new(:user, %{"text" => "Next task"})]}
    assert {:ok, second} = hook.(later, %{session: session})

    assert Enum.at(first.entries, 2).payload["output"] ==
             Enum.at(second.entries, 2).payload["output"]

    assert length(Test.requests(client)) == 1
    Test.verify!(client)
    Test.close(client)
  end

  test "recent results and non-reproducible tools remain untouched", %{session: session} do
    client = Test.client()
    hook = SystemOneCompaction.hook(Keyword.put(options(client), :preserve_recent_entries, 3))
    {recent, _result} = request("read", String.duplicate("a", 2_000))
    assert {:ok, ^recent} = hook.(recent, %{session: session})

    hook = SystemOneCompaction.hook(options(client))
    {bash, _result} = request("bash", String.duplicate("a", 2_000))
    assert {:ok, ^bash} = hook.(bash, %{session: session})

    {instructions, _result} = request("read", String.duplicate("a", 2_000))

    instructions = %{
      instructions
      | entries:
          List.update_at(instructions.entries, 2, fn entry ->
            payload =
              Map.put(
                entry.payload,
                "arguments",
                Map.put(entry.payload["arguments"], "path", "AGENTS.md")
              )

            %{entry | payload: payload}
          end)
    }

    assert {:ok, ^instructions} = hook.(instructions, %{session: session})
    assert Test.requests(client) == []
    Test.close(client)
  end

  test "an old necessary read is preserved when the scorer assigns a high keep score", %{
    session: session
  } do
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.95}})
    {request, result} = request("read", String.duplicate("required fact\n", 500))

    assert {:ok, ^request} =
             SystemOneCompaction.prepare(request, %{session: session}, options(client))

    assert List.last(request.entries).payload["output"] == result.payload["output"]

    assert {:ok, %{value: %{"last_outcome" => "insufficient", "elisions" => %{}}}} =
             Session.document(session, "systemone_compaction")

    assert length(Test.requests(client)) == 1
    Test.verify!(client)
    Test.close(client)
  end

  test "malformed ReqLLM answers leave the request unchanged", %{session: session} do
    client = Test.client()
    Test.stub_response(client, %{"model" => "jev-1.13.0", "answers" => %{}})
    {request, _result} = request("read", String.duplicate("a", 2_000))

    assert {:ok, ^request} =
             SystemOneCompaction.prepare(request, %{session: session}, options(client))

    assert {:ok, %{value: %{"attempts" => 1, "elisions" => %{}}}} =
             Session.document(session, "systemone_compaction")

    Test.verify!(client)
    Test.close(client)
  end

  @economics %{
    "model" => "test:model",
    "input_per_million" => 2.0,
    "cached_input_per_million" => 0.2,
    "prefill_ms_per_1k" => 500,
    "scorer_ms" => 5,
    "scorer_usd" => 0.00001
  }

  test "missing cache metadata protects the whole previous input without double counting" do
    {request, _} = request("read", String.duplicate("a", 8_000))

    previous = %{
      "model" => request.model,
      "input_tokens" => 1_800,
      "cache_read_tokens" => 1_200,
      "cache_write_tokens" => 150
    }

    worthwhile? = fn usage ->
      last = Entry.new(:assistant, %{}, usage: usage)
      input = %{request | entries: request.entries ++ [last]}
      LemieuxSystemOneCompaction.Economics.worthwhile?(input, 3_100, @economics, :forecast)
    end

    refute worthwhile?.(previous)
    assert worthwhile?.(Map.put(previous, "input_includes_cached", true))
    assert worthwhile?.(Map.put(previous, "cache_reporting", %{"read" => true}))
  end

  test "a fresh write can outweigh scoring a read even before the first cache hit", %{
    session: session
  } do
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.01}})
    on_exit(fn -> Test.close(client) end)
    {request, _} = request("read", String.duplicate("a", 8_000))
    snapshot = Entry.new(:request, Lemieux.RequestSnapshot.build(request, id: "prior"))

    reply =
      Entry.new(:assistant, %{"content" => []},
        usage: %{
          "model" => request.model,
          "request_id" => "prior",
          "input_tokens" => 10,
          "output_tokens" => 1,
          "cache_reporting" => %{"read" => true, "write" => true},
          "cache_read_tokens" => 0,
          "cache_write_tokens" => 2_100
        }
      )

    opts =
      Keyword.merge(options(client),
        economics: @economics,
        input_per_million: 0.1,
        output_per_million: 0
      )

    warm = %{request | entries: request.entries ++ [snapshot, reply]}
    auto = Keyword.put(opts, :economics, :auto)
    assert {:ok, ^warm} = SystemOneCompaction.prepare(warm, %{session: session}, auto)
    assert {:ok, ^warm} = SystemOneCompaction.prepare(warm, %{session: session}, opts)
    assert Test.requests(client) == []

    expired = %{reply | at: DateTime.add(reply.at, -301)}
    cold = %{request | entries: request.entries ++ [snapshot, expired]}
    assert {:ok, _} = SystemOneCompaction.prepare(cold, %{session: session}, auto)
    assert length(Test.requests(client)) == 1
    Test.verify!(client)
  end

  test "the automatic cache check needs no tariff unless a dollar cap applies", %{
    session: session
  } do
    client = Test.client()
    on_exit(fn -> Test.close(client) end)
    Test.stub(client, %{"keep_1" => {:noul, 0.01}})
    {request, _} = request("read", String.duplicate("a", 8_000))
    auto = Keyword.put(options(client), :economics, :auto)
    capped = Keyword.merge(auto, max_cost_usd: 1.0, reservation_per_call_usd: 0.1)

    assert {:ok, ^request} = SystemOneCompaction.prepare(request, %{session: session}, capped)
    assert Test.requests(client) == []
    assert {:ok, projected} = SystemOneCompaction.prepare(request, %{session: session}, auto)
    assert List.last(projected.entries).payload["output"] =~ "rerun the tool"
    assert length(Test.requests(client)) == 1
    Test.verify!(client)
  end

  test "the optional forecast refuses a mismatched model, lost cache, cost and latency before scoring",
       %{session: session} do
    client = Test.client()
    {request, _} = request("read", String.duplicate("a", 8_000))

    cached =
      Entry.new(:assistant, %{}, usage: %{"model" => request.model, "cache_read_tokens" => 3_000})

    warm = %{request | entries: request.entries ++ [cached]}

    for {input, policy} <- [
          {request, %{@economics | "model" => "another:model"}},
          {request, %{@economics | "scorer_usd" => 1.0}},
          {request, %{@economics | "scorer_ms" => 10_000}},
          {warm, @economics}
        ] do
      opts =
        Keyword.merge(options(client),
          economics: policy,
          input_per_million: 0.1,
          output_per_million: 0
        )

      assert {:ok, ^input} = SystemOneCompaction.prepare(input, %{session: session}, opts)
    end

    unpriced = Keyword.put(options(client), :economics, @economics)
    assert {:ok, ^request} = SystemOneCompaction.prepare(request, %{session: session}, unpriced)
    assert Test.requests(client) == []
    Test.close(client)
  end

  test "the forecast checks observed cost too and accounts for an unprofitable score", %{
    session: session
  } do
    client = Test.client()

    Test.stub(client, %{"keep_1" => {:noul, 0.01}},
      usage: %{input_tokens: 5_000, output_tokens: 1}
    )

    {request, _} = request("read", String.duplicate("a", 8_000))

    opts =
      Keyword.merge(options(client),
        economics: @economics,
        input_per_million: 1.0,
        output_per_million: 0
      )

    assert {:ok, ^request} = SystemOneCompaction.prepare(request, %{session: session}, opts)

    assert {:ok, %{value: %{"last_outcome" => "insufficient", "spent_usd" => 0.005}}} =
             Session.document(session, "systemone_compaction")

    Test.verify!(client)
    Test.close(client)
  end

  test "a large cold read clears both checks and the policy needs complete prices", %{
    session: session
  } do
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.01}}, usage: %{input_tokens: 15, output_tokens: 1})
    {request, _} = request("read", String.duplicate("a", 8_000))

    opts =
      Keyword.merge(options(client),
        economics: @economics,
        input_per_million: 1.0,
        output_per_million: 0
      )

    assert {:ok, selected} = SystemOneCompaction.prepare(request, %{session: session}, opts)
    assert List.last(selected.entries).payload["output"] =~ "shortened"

    assert_raise ArgumentError, ~r/economics/, fn ->
      SystemOneCompaction.hook(economics: Map.delete(@economics, "scorer_usd"))
    end

    Test.verify!(client)
    Test.close(client)
  end

  test "a small projected saving is rejected after the ReqLLM call", %{session: session} do
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.01}})
    {request, _result} = request("read", String.duplicate("a", 2_000))
    opts = Keyword.put(options(client), :min_saved_tokens, 10_000)

    assert {:ok, ^request} = SystemOneCompaction.prepare(request, %{session: session}, opts)

    assert {:ok, %{value: %{"last_outcome" => "insufficient", "elisions" => %{}}}} =
             Session.document(session, "systemone_compaction")

    assert length(Test.requests(client)) == 1
    Test.verify!(client)
    Test.close(client)
  end

  test "scorer usage is visible to the host and a reserved local cap stops later calls", %{
    session: session
  } do
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.01}}, usage: %{input_tokens: 100, output_tokens: 2})
    {request, _result} = request("read", String.duplicate("source line\n", 500))

    opts =
      Keyword.merge(options(client),
        mode: :shadow,
        max_evaluations: 2,
        max_cost_usd: 0.003,
        reservation_per_call_usd: 0.003,
        input_per_million: 1.0,
        output_per_million: 0.0
      )

    assert {:ok, ^request} = SystemOneCompaction.prepare(request, %{session: session}, opts)
    assert {:ok, %{value: document}} = Session.document(session, "systemone_compaction")
    assert_in_delta document["spent_usd"], 0.0001, 0.00000001
    assert_in_delta Session.budget(session).spent_usd, 0.0001, 0.00000001
    assert Session.snapshot(session).usage.direct["input_tokens"] == 100
    refute Session.snapshot(session).context.measured?

    later = %{request | entries: request.entries ++ [Entry.new(:user, %{"text" => "Later"})]}
    assert {:ok, ^later} = SystemOneCompaction.prepare(later, %{session: session}, opts)
    assert length(Test.requests(client)) == 1
    Test.verify!(client)
    Test.close(client)
  end

  test "a capped host skips the scorer until its call has a budget reservation", %{
    runtime: runtime,
    store: store
  } do
    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Lemieux.Providers.Scripted.new([]),
        store: store,
        model: "test:model",
        max_cost_usd: 0.01,
        tools: [Lemieux.Tools.Read]
      )

    client = Test.client()
    {request, _result} = request("read", String.duplicate("source line\n", 500))

    assert {:ok, ^request} =
             SystemOneCompaction.prepare(request, %{session: session}, options(client))

    assert Test.requests(client) == []

    Test.stub(client, %{"keep_1" => {:noul, 0.01}}, usage: %{input_tokens: 30, output_tokens: 1})

    opts =
      Keyword.merge(options(client),
        reservation_per_call_usd: 0.005,
        input_per_million: 0.04,
        output_per_million: 0.0
      )

    assert {:ok, projected} = SystemOneCompaction.prepare(request, %{session: session}, opts)
    assert projected != request
    assert_in_delta Session.budget(session).spent_usd, 30 * 0.04 / 1_000_000, 1.0e-12
    Test.verify!(client)
    Test.close(client)
  end

  test "a whole-job ceiling admits one score and keeps the final slot for generation", %{
    runtime: runtime,
    store: store
  } do
    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Lemieux.Providers.Scripted.new([]),
        store: store,
        model: "test:model",
        job_limits: [max_requests: 2, max_cost_usd: 0.01],
        tools: [Lemieux.Tools.Read]
      )

    %{job_budget: budget} = Session.delegation_context(session)
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.01}}, usage: %{input_tokens: 30, output_tokens: 1})
    {request, _result} = request("read", String.duplicate("source line\n", 500))

    opts =
      Keyword.merge(options(client),
        reservation_per_call_usd: 0.005,
        input_per_million: 0.04,
        output_per_million: 0.0
      )

    assert {:ok, projected} =
             SystemOneCompaction.prepare(request, %{session: session, job_budget: budget}, opts)

    assert projected != request
    assert %{job: %{requests: 1, spent_usd: cost}} = Session.budget(session)
    assert cost == 0.000002

    assert {:ok, %{value: %{"requests" => 1, "active" => 0}}} =
             Session.document(session, Lemieux.JobBudget.namespace())

    {later, _} = request("read", String.duplicate("another source line\n", 500))

    assert {:ok, ^later} =
             SystemOneCompaction.prepare(
               later,
               %{session: session, job_budget: budget},
               Keyword.put(opts, :max_evaluations, 2)
             )

    assert length(Test.requests(client)) == 1
    assert :ok = Lemieux.JobBudget.check(budget, 0.001, 1)
    Test.verify!(client)
    Test.close(client)
  end

  test "a cancelled projection leaves a claim so resume cannot buy the same decision", %{
    session: session
  } do
    parent = self()
    client = Test.client()

    Test.stub_callback(client, fn _ ->
      send(parent, {:waiting, self()})
      Process.sleep(:timer.minutes(1))
    end)

    {request, _} = request("read", String.duplicate("source line\n", 500))
    ctx = %{session: session}
    opts = options(client)
    hook = spawn(fn -> SystemOneCompaction.prepare(request, ctx, opts) end)
    assert_receive {:waiting, worker}
    ref = Process.monitor(worker)
    Process.exit(hook, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}

    assert {:ok, %{value: %{"pending" => key}}} =
             Session.document(session, "systemone_compaction")

    assert byte_size(key) == 64
    assert Session.budget(session).spent_usd == nil
    assert {:ok, ^request} = SystemOneCompaction.prepare(request, ctx, opts)
    assert length(Test.requests(client)) == 1
    Test.verify!(client)
    Test.close(client)
  end

  test "a ReqLLM exception cannot deny the pending model request", %{session: session} do
    client = Test.client()
    Test.stub_callback(client, fn _request -> raise "sensitive ReqLLM failure" end)
    {request, _result} = request("read", String.duplicate("a", 2_000))

    assert {:ok, ^request} =
             SystemOneCompaction.prepare(request, %{session: session}, options(client))

    assert {:ok, %{value: %{"last_outcome" => "failed", "attempts" => 1}}} =
             Session.document(session, "systemone_compaction")

    Test.verify!(client)
    Test.close(client)
  end

  test "the prepared model turn uses the projection while the session transcript keeps full output",
       %{
         runtime: runtime,
         store: store,
         tmp_dir: path
       } do
    File.write!(Path.join(path, "large.txt"), String.duplicate("source line\n", 500))
    client = Test.client()
    Test.stub(client, %{"keep_1" => {:noul, 0.01}})

    provider =
      Lemieux.Providers.Scripted.new([
        [
          {:tool_call, %{id: "read-1", name: "read", arguments: %{"path" => "large.txt"}}},
          {:done, :tool_calls}
        ],
        [{:text_delta, "done"}, {:done, :stop}]
      ])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: provider,
        store: store,
        model: "test:model",
        cwd: path,
        context_window: 1_000_000,
        tools: [Lemieux.Tools.Read],
        subscriber: self(),
        hooks: [prepare_next_turn: SystemOneCompaction.hook(options(client))]
      )

    id = Session.id(session)
    :ok = Session.prompt(session, "Read the large file")
    assert_receive {:lemieux, ^id, {:finished, :stop}}, 5_000

    assert [_first, second] = Lemieux.Providers.Scripted.requests(provider)

    assert [%Entry{payload: %{"output" => sent_output}}] =
             Enum.filter(second.entries, &(&1.type == :tool_result))

    assert sent_output =~ "rerun the tool"

    assert [%Entry{payload: %{"output" => stored_output}}] =
             Session.snapshot(session).entries
             |> Enum.filter(&(&1.type == :tool_result))

    assert stored_output =~ "source line"
    assert byte_size(stored_output) > byte_size(sent_output)
    assert length(Test.requests(client)) == 1

    :ok =
      DynamicSupervisor.terminate_child(
        Lemieux.Supervisor.session_supervisor(runtime),
        session
      )

    resumed_provider =
      Lemieux.Providers.Scripted.new([[{:text_delta, "resumed"}, {:done, :stop}]])

    {:ok, resumed} =
      Lemieux.resume_session(
        supervisor: runtime,
        provider: resumed_provider,
        store: store,
        resume: id,
        cwd: path,
        hooks: [prepare_next_turn: SystemOneCompaction.hook(options(client))],
        subscriber: self()
      )

    :ok = Session.prompt(resumed, "Continue")
    assert_receive {:lemieux, ^id, {:finished, :stop}}, 5_000
    assert [resumed_request] = Lemieux.Providers.Scripted.requests(resumed_provider)

    assert [%Entry{payload: %{"output" => resumed_output}}] =
             Enum.filter(resumed_request.entries, &(&1.type == :tool_result))

    assert resumed_output == sent_output
    assert length(Test.requests(client)) == 1
    Test.verify!(client)
    Test.close(client)
  end

  defp options(client) do
    [
      client: client,
      activation_tokens: 1,
      preserve_recent_entries: 0,
      min_result_chars: 1,
      min_saved_tokens: 1,
      max_evaluations: 1
    ]
  end

  defp request(tool, output) do
    user = Entry.new(:user, %{"text" => "Find the implementation"})

    assistant =
      Entry.new(:assistant, %{
        "content" => [],
        "tool_calls" => [%{"id" => "call-1", "name" => tool, "arguments" => %{"path" => "a.ex"}}]
      })

    result =
      Entry.new(:tool_result, %{
        "call_id" => "call-1",
        "name" => tool,
        "arguments" => %{"path" => "a.ex"},
        "output" => output,
        "error" => false
      })

    {%Request{
       model: "test:model",
       entries: [user, assistant, result],
       tools: [Lemieux.Tools.Read]
     }, result}
  end
end
