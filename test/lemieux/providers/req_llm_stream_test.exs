defmodule Lemieux.Providers.ReqLLMStreamTest do
  # Wire-level behaviour of the adapter against a local HTTP fixture: what a
  # request carries, and what a stream that ends badly becomes. No network.
  use ExUnit.Case, async: true

  alias Lemieux.{Entry, Provider, Request}
  alias Lemieux.Extensions.Planning
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Provider.Interrupted
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.Store.JSONL
  alias LemieuxTest.HTTPFixture

  defmodule FixtureTool do
    @moduledoc false
    @behaviour Lemieux.Tool

    @impl true
    def name, do: "fixture_tool"

    @impl true
    def description, do: "A tool whose schema has required and optional properties."

    @impl true
    def schema do
      %{
        "type" => "object",
        "properties" => %{
          "command" => %{"type" => "string"},
          "task_id" => %{"type" => "string"},
          "note" => %{"type" => "string"},
          "label" => %{"type" => "string"}
        },
        "required" => ["label"]
      }
    end

    @impl true
    def run(_args, _context), do: {:ok, "ran"}
  end

  describe "Anthropic prompt caching" do
    @tag :tmp_dir
    test "a pending plan stays visible after the reusable history marker", %{tmp_dir: dir} do
      runtime = Module.concat(__MODULE__, CacheRuntime)
      start_supervised!({Lemieux.Supervisor, name: runtime})
      provider = anthropic(self(), 200, sse(complete_answer("Next.")))

      {:ok, session} =
        Lemieux.start_session(
          supervisor: runtime,
          store: JSONL.new(dir),
          provider: provider,
          model: "anthropic:claude-haiku-4-5",
          subscriber: self(),
          harness: Planning.apply(%Lemieux.Harness{}, [])
        )

      id = Lemieux.Session.id(session)

      assert {:ok, _} =
               Planning.set(session, [
                 %{"title" => "inspect", "status" => "pending"}
               ])

      assert :ok = Lemieux.Session.prompt(session, "Start.")
      assert_receive {:wire, body}
      assert_receive {:lemieux, ^id, {:finished, :stop}}
      assert [question, plan] = body["messages"]
      assert JSON.encode!(plan) =~ "Current session plan"
      refute JSON.encode!(plan) =~ "cache_control"
      assert JSON.encode!(question) =~ "cache_control"
    end

    test "large parallel waves keep the prior checkpoint without splitting tool results" do
      for {n, text, prior?} <- [{9, "working", false}, {10, nil, true}, {10, "working", true}] do
        calls = for id <- 1..n, do: %{"id" => "call-#{id}", "name" => "read", "arguments" => %{}}
        parts = if text, do: [%{"type" => "text", "text" => text}], else: []
        answer = Entry.new(:assistant, %{"content" => parts, "tool_calls" => calls})

        results =
          for call <- calls,
              do:
                Entry.new(:tool_result, %{
                  "call_id" => call["id"],
                  "name" => "read",
                  "output" => "ok"
                })

        entries =
          [Entry.new(:user, %{"text" => "inspect"}), answer] ++
            results ++ [Entry.new(:user, %{"text" => "plan"})]

        request = claude_request(entries: entries, context: %{request_local_tail: 1})
        owner = self()

        assert :ok =
                 Provider.run(
                   anthropic(owner, 200, sse(complete_answer("ok"))),
                   request,
                   &send(owner, &1)
                 )

        assert_receive {:wire, body}
        assert [prior, _answer, group, plan] = body["messages"]
        assert JSON.encode!(prior) =~ "cache_control" == prior?
        assert length(group["content"]) == n
        assert List.last(group["content"])["cache_control"]
        refute JSON.encode!(plan) =~ "cache_control"
      end
    end

    test "Azure marks the tool result itself and keeps its error flag" do
      answer =
        Entry.new(:assistant, %{
          "content" => [],
          "tool_calls" => [%{"name" => "read", "id" => "r", "arguments" => %{}}]
        })

      result =
        Entry.new(:tool_result, %{
          "call_id" => "r",
          "name" => "read",
          "output" => "denied",
          "error" => true
        })

      entries = [Entry.new(:user, %{"text" => "inspect"}), answer, result]
      request = claude_request(model: "azure:claude-sonnet-4-5", entries: entries)
      owner = self()

      provider =
        anthropic(owner, 200, sse(complete_answer("ok")),
          api_key_provider: :azure,
          deployment: "fixture"
        )

      assert :ok = Provider.run(provider, request, &send(owner, &1))
      assert_receive {:wire, body}

      assert [
               %{
                 "type" => "tool_result",
                 "is_error" => true,
                 "cache_control" => %{},
                 "tool_use_id" => "r"
               }
             ] = List.last(body["messages"])["content"]
    end

    test "reported zeroes remain known on the wire" do
      owner = self()
      [start | rest] = complete_answer("ok")

      start =
        update_in(
          start["message"]["usage"],
          &Map.merge(&1, %{"cache_read_input_tokens" => 0, "cache_creation_input_tokens" => 0})
        )

      assert :ok =
               Provider.run(
                 anthropic(owner, 200, sse([start | rest])),
                 claude_request(),
                 &send(owner, &1)
               )

      assert_receive {:usage, usage}
      assert usage["cache_reporting"] == %{"read" => true, "write" => true}
    end

    test "Azure supports static controls and an explicit history marker" do
      owner = self()

      provider =
        anthropic(owner, 200, sse(complete_answer("ok")),
          api_key_provider: :azure,
          deployment: "fixture"
        )

      request = claude_request(model: "azure:claude-sonnet-4-5")
      assert :ok = Provider.run(provider, request, &send(owner, &1))
      assert_receive {:wire, body}
      assert JSON.encode!(body["system"]) =~ "cache_control"
      assert JSON.encode!(body["messages"]) =~ "cache_control"
    end

    test "a direct stream reports realtime cost when the catalog also has batch pricing" do
      owner = self()
      provider = anthropic(owner, 200, sse(complete_answer("Priced.")))

      assert :ok = Provider.run(provider, claude_request(), &send(owner, &1))
      assert_receive {:usage, usage}
      assert usage["pricing"]["status"] == "priced"

      assert_in_delta usage["total_cost"],
                      (usage["input_tokens"] + usage["output_tokens"] * 5) / 1_000_000,
                      1.0e-10
    end

    test "a stream derives confirmed endpoint pricing facts with an empty explicit context" do
      # ReqLLM 1.29 derives the Messages API fact from the actual endpoint.
      # An empty caller context must not discard those confirmed facts or
      # replace successfully calculated pricing with the list-rate fallback.
      owner = self()
      provider = anthropic(owner, 200, sse(complete_answer("Unpriced.")))
      request = claude_request(params: [pricing_context: %{}])

      assert :ok = Provider.run(provider, request, &send(owner, &1))
      assert_receive {:usage, usage}
      assert usage["pricing"]["status"] == "priced"
      assert is_number(usage["total_cost"])

      assert_in_delta usage["total_cost"],
                      (usage["input_tokens"] + usage["output_tokens"] * 5) / 1_000_000,
                      1.0e-10

      assert Lemieux.Usage.cost_usd(usage) == usage["total_cost"]
    end

    test "a direct stream to a model whose tariff ReqLLM cannot resolve is priced at list rates" do
      # gpt-6-luna's tariff has service-tier modifiers no context resolves, so
      # ReqLLM reports its usage unpriced; under a dollar cap that left the
      # session's spend unknown after the first answer. See the matching
      # estimate test in ReqLLMTest for when to move this to another model.
      owner = self()
      model = "openai:gpt-6-luna"
      {:ok, %{cost: %{input: input_rate, output: output_rate}}} = ReqLLM.model(model)

      body =
        openai_sse([
          %{choices: [text_choice("ok", "stop")]},
          %{
            choices: [],
            usage: %{prompt_tokens: 2_000, completion_tokens: 10, total_tokens: 2_010}
          }
        ])

      provider = openai(owner, 200, body)

      assert :ok = Provider.run(provider, openai_request(model: model), &send(owner, &1))
      assert_receive {:usage, usage}

      assert usage["input_tokens"] == 2_000
      assert usage["pricing"]["status"] == "list_rates"

      assert_in_delta usage["cost_usd"],
                      (2_000 * input_rate + 10 * output_rate) / 1_000_000,
                      1.0e-10
    end

    test "list-rate pricing reads OpenAI's cached count out of its input count" do
      owner = self()
      model = "openai:gpt-6-luna"
      {:ok, %{cost: rates}} = ReqLLM.model(model)

      body =
        openai_sse([
          %{choices: [text_choice("ok", "stop")]},
          %{
            choices: [],
            usage: %{
              prompt_tokens: 2_000,
              completion_tokens: 10,
              total_tokens: 2_010,
              prompt_tokens_details: %{cached_tokens: 500}
            }
          }
        ])

      provider = openai(owner, 200, body)

      assert :ok = Provider.run(provider, openai_request(model: model), &send(owner, &1))
      assert_receive {:usage, usage}
      assert usage["pricing"]["status"] == "list_rates"

      assert_in_delta usage["cost_usd"],
                      (1_500 * rates.input + 500 * rates.cache_read + 10 * rates.output) /
                        1_000_000,
                      1.0e-10
    end

    test "list-rate pricing takes Anthropic's reads and writes from beside its input count" do
      owner = self()
      model = "anthropic:claude-sonnet-5"
      {:ok, %{cost: rates}} = ReqLLM.model(model)

      start =
        put_in(message_start()["message"]["usage"], %{
          "input_tokens" => 12,
          "cache_read_input_tokens" => 500,
          "cache_creation_input_tokens" => 100,
          "output_tokens" => 1
        })

      [_start | rest] = complete_answer("Cached.")
      provider = anthropic(owner, 200, sse([start | rest]))

      assert :ok = Provider.run(provider, claude_request(model: model), &send(owner, &1))
      assert_receive {:usage, usage}
      assert usage["pricing"]["status"] == "list_rates"

      assert_in_delta usage["cost_usd"],
                      (12 * rates.input + 500 * rates.cache_read + 100 * rates.cache_write +
                         usage["output_tokens"] * rates.output) / 1_000_000,
                      1.0e-10
    end

    test "is on by default: the tools, the system prompt and the last message carry a breakpoint" do
      owner = self()
      provider = anthropic(owner, 200, sse(complete_answer("Short answer.")))

      assert :ok = Provider.run(provider, claude_request(tools: [FixtureTool]), &send(owner, &1))
      assert_receive {:wire, body}

      assert [%{"cache_control" => %{"type" => "ephemeral"}}] = body["system"]
      assert %{"cache_control" => %{"type" => "ephemeral"}} = List.last(body["tools"])

      assert %{"content" => content} = List.last(body["messages"])
      assert %{"cache_control" => %{"type" => "ephemeral"}} = List.last(content)
      assert_receive {:done, :stop}
    end

    test "an explicit anthropic_prompt_cache: false turns it off" do
      owner = self()

      provider =
        anthropic(owner, 200, sse(complete_answer("Short answer.")),
          anthropic_prompt_cache: false
        )

      assert :ok = Provider.run(provider, claude_request(), &send(owner, &1))
      assert_receive {:wire, body}

      refute JSON.encode!(body) =~ "cache_control"
    end

    test "cache reads and writes reach the usage contract" do
      owner = self()

      start =
        put_in(message_start()["message"]["usage"], %{
          "input_tokens" => 12,
          "cache_read_input_tokens" => 500,
          "cache_creation_input_tokens" => 100,
          "output_tokens" => 1
        })

      [_start | rest] = complete_answer("Cached.")
      provider = anthropic(owner, 200, sse([start | rest]))

      assert :ok = Provider.run(provider, claude_request(), &send(owner, &1))
      assert_receive {:usage, usage}

      normalized = Lemieux.Usage.normalize(usage, "anthropic:claude-haiku-4-5")
      assert normalized["cache_read_tokens"] == 500
      assert normalized["cache_write_tokens"] == 100
    end

    test "a request params opt-out wins over the default" do
      owner = self()
      provider = anthropic(owner, 200, sse(complete_answer("Short answer.")))

      request = claude_request(params: [anthropic_prompt_cache: false])

      assert :ok = Provider.run(provider, request, &send(owner, &1))
      assert_receive {:wire, body}
      refute JSON.encode!(body) =~ "cache_control"
    end

    test "is never asked of a provider that would reject the option" do
      owner = self()
      provider = openai(owner, 200, openai_sse([%{choices: [text_choice("ok", "stop")]}]))

      assert :ok = Provider.run(provider, openai_request(), &send(owner, &1))
      assert_receive {:wire, body}
      refute JSON.encode!(body) =~ "cache_control"
      assert_receive {:done, :stop}
    end
  end

  # OpenAI routes a cache hit by `prompt_cache_key`; without one, a benchmark
  # of Codex sessions read 7.7–11% of its input from cache (#34).
  describe "OpenAI prompt cache key" do
    test "consecutive Codex requests preserve the prefix and report cache-adjusted comparisons" do
      owner = self()

      request =
        Request.new("openai_codex:gpt-5.6",
          system: "Stable instructions.",
          tools: [FixtureTool],
          entries: [Entry.new(:user, %{"text" => "Inspect this."})],
          context: %{agent_id: "CACHE-SESSION"}
        )

      body = fn cached ->
        sse([
          %{
            "type" => "response.completed",
            "response" => %{
              "id" => "r",
              "output" => [],
              "usage" => %{
                "input_tokens" => 10_000,
                "output_tokens" => 10,
                "input_tokens_details" => %{"cached_tokens" => cached}
              }
            }
          }
        ])
      end

      assert :ok = Provider.run(codex(owner, body.(0)), request, &send(owner, &1))
      assert_receive {:wire, first}
      assert_receive {:usage, cold}

      next = %{
        request
        | entries:
            request.entries ++
              [
                Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => "Findings."}]}),
                Entry.new(:user, %{"text" => "Continue."})
              ]
      }

      assert :ok = Provider.run(codex(owner, body.(9_000)), next, &send(owner, &1))
      assert_receive {:wire, second}
      assert_receive {:usage, warm}
      assert first["prompt_cache_key"] == second["prompt_cache_key"]
      assert Enum.any?(second["input"], &(&1["role"] == "assistant"))
      assert first["instructions"] == second["instructions"]
      assert first["tools"] == second["tools"]
      assert Enum.take(second["input"], length(first["input"])) == first["input"]
      assert warm["cache_read_tokens"] == 9_000
      assert warm["cost_basis"] == "api_equivalent"
      assert is_number(warm["cost_usd"]), inspect(warm)
      assert is_number(cold["cost_usd"]), inspect(cold)
      assert warm["cost_usd"] < cold["cost_usd"]
    end

    test "a session's requests carry one stable key, and another session's another" do
      owner = self()
      first = session_request("01SESSIONA")

      assert :ok = Provider.run(openai(owner, 200, answer()), first, &send(owner, &1))
      assert_receive {:wire, %{"prompt_cache_key" => key}}
      assert key =~ ~r/^lemieux-[0-9a-f]{32}$/
      refute key =~ "01SESSIONA"

      assert :ok = Provider.run(openai(owner, 200, answer()), first, &send(owner, &1))
      assert_receive {:wire, %{"prompt_cache_key" => ^key}}

      other = session_request("01SESSIONB")
      assert :ok = Provider.run(openai(owner, 200, answer()), other, &send(owner, &1))
      assert_receive {:wire, %{"prompt_cache_key" => other_key}}
      refute other_key == key
    end

    test "reaches the Codex backend's request body" do
      owner = self()
      completed = %{"type" => "response.completed", "response" => %{"id" => "r", "output" => []}}

      request =
        Request.new("openai_codex:gpt-5.1-codex",
          entries: [Entry.new(:user, %{"text" => "Say something."})],
          context: %{agent_id: "01SESSIONA"}
        )

      assert :ok = Provider.run(codex(owner, sse([completed])), request, &send(owner, &1))
      assert_receive {:wire, %{"prompt_cache_key" => "lemieux-" <> _digest}}
    end

    test "a host's own key wins, and false turns it off" do
      owner = self()

      own = session_request("01SESSIONA", params: [prompt_cache_key: "tenant-7"])
      assert :ok = Provider.run(openai(owner, 200, answer()), own, &send(owner, &1))
      assert_receive {:wire, %{"prompt_cache_key" => "tenant-7"}}

      off = session_request("01SESSIONA", params: [prompt_cache_key: false])
      assert :ok = Provider.run(openai(owner, 200, answer()), off, &send(owner, &1))
      assert_receive {:wire, body}
      refute Map.has_key?(body, "prompt_cache_key")
    end

    test "a request with no session behind it carries none" do
      owner = self()

      assert :ok = Provider.run(openai(owner, 200, answer()), openai_request(), &send(owner, &1))
      assert_receive {:wire, body}
      refute Map.has_key?(body, "prompt_cache_key")
    end

    test "is never sent to a provider that did not ask for it" do
      owner = self()
      request = claude_request(context: %{agent_id: "01SESSIONA"})

      assert :ok =
               Provider.run(
                 anthropic(owner, 200, sse(complete_answer("ok"))),
                 request,
                 &send(owner, &1)
               )

      assert_receive {:wire, body}
      refute JSON.encode!(body) =~ "prompt_cache_key"
    end
  end

  describe "a stream that broke off" do
    @tag :tmp_dir
    test "an Anthropic overload keeps the partial answer and the typed retryable error", %{
      tmp_dir: dir
    } do
      owner = self()

      events = [
        message_start(),
        text_block_start(),
        text_delta("Half an ans"),
        %{
          "type" => "error",
          "error" => %{"type" => "overloaded_error", "message" => "Overloaded"}
        }
      ]

      provider = anthropic(owner, 200, sse(events))

      runtime = Module.concat(__MODULE__, OverloadRuntime)
      start_supervised!({Lemieux.Supervisor, name: runtime})
      store = JSONL.new(dir)

      assert {:ok, session} =
               Lemieux.start_session(
                 supervisor: runtime,
                 store: store,
                 provider: provider,
                 model: claude_request().model,
                 tools: [],
                 provider_retry: false,
                 subscriber: self()
               )

      id = Lemieux.Session.id(session)
      assert :ok = Lemieux.Session.prompt(session, "Say something.")
      assert_receive {:lemieux, ^id, {:text_delta, %{text: "Half an ans"}}}
      assert_receive {:lemieux, ^id, {:error, %ReqLLM.Error.API.Request{} = reason}}
      assert ProviderError.code(reason) == "overloaded_error"
      assert ProviderError.category(reason) == :server
      assert ProviderError.transient?(reason)
      assert ProviderError.retryable?(reason)
      assert_receive {:lemieux, ^id, {:finished, :error}}

      # On a typed stream error ReqLLM returns no assembled message. The
      # turn still checkpoints the deltas and marks them partial for retry.
      assert {:ok, entries} = Lemieux.Store.read(store, id)
      assert [answer] = Enum.filter(entries, &(&1.type == :assistant))
      assert %{"partial" => true, "content" => [%{"text" => "Half an ans"}]} = answer.payload
    end

    test "a complete Anthropic answer is not mistaken for one" do
      owner = self()
      provider = anthropic(owner, 200, sse(complete_answer("All of it.")))

      assert :ok = Provider.run(provider, claude_request(), &send(owner, &1))
      assert_receive {:message, message}
      refute Map.has_key?(message, "partial")
      assert_receive {:done, :stop}
    end

    test "an OpenAI-compatible error event inside a 200 keeps the provider's sentence" do
      owner = self()

      body =
        openai_sse(
          [%{choices: [%{index: 0, delta: %{content: "partial answer"}}]}],
          ~s({"error":{"message":"upstream overloaded"}})
        )

      provider = openai(owner, 200, body)

      assert {:error, %Interrupted{detail: "upstream overloaded", finish_reason: :error} = reason} =
               Provider.run(provider, openai_request(), &send(owner, &1))

      assert ProviderError.message(reason) =~ "upstream overloaded"
      assert ProviderError.transient?(reason)

      # ReqLLM assembles no message for this one; the deltas are what arrived.
      assert_receive {:text_delta, "partial answer"}
      refute_receive {:done, _stop}
    end

    # The ChatGPT Codex backend refused a benchmark task with this event (#32).
    # Its code is what tells a policy refusal from the provider breaking off,
    # which would be retried, and every retry another flagged request.
    test "an OpenAI Responses error event keeps its code, and a refusal is not retried" do
      owner = self()

      events = [
        %{"type" => "response.created", "response" => %{"id" => "resp_1"}},
        %{
          "type" => "error",
          "error" => %{
            "code" => "cyber_policy",
            "type" => "invalid_request",
            "message" => "This request was flagged."
          }
        }
      ]

      provider = openai(owner, 200, sse(events), "openai_responses")

      assert {:error,
              %Interrupted{code: "cyber_policy", detail: "This request was flagged."} = reason} =
               Provider.run(provider, openai_request(), &send(owner, &1))

      assert ProviderError.category(reason) == :refused
      assert ProviderError.code(reason) == "cyber_policy"
      refute ProviderError.transient?(reason)
      refute_receive {:done, _stop}
    end

    test "a stream without a terminal marker is only suspect on Claude's wire" do
      # OpenAI-compatible servers are not all as careful about `[DONE]`; a
      # finish reason there is enough, and its absence is not treated as a cut.
      owner = self()
      body = openai_sse([%{choices: [%{index: 0, delta: %{content: "fine"}}]}], nil)
      provider = openai(owner, 200, body)

      assert :ok = Provider.run(provider, openai_request(), &send(owner, &1))
      assert_receive {:done, _stop}
    end
  end

  describe "an overflow refusal" do
    @prompt_too_long ~s({"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 213462 tokens > 200000 maximum"}})

    test "from Anthropic is a context limit, with the window it stated" do
      owner = self()
      provider = anthropic(owner, 400, @prompt_too_long)

      assert {:error, reason} = Provider.run(provider, claude_request(), &send(owner, &1))

      assert ProviderError.context_limit?(reason)
      assert ProviderError.stated_context_window(reason) == 200_000
      assert ProviderError.message(reason) =~ "prompt is too long"
      # The metadata event still sees the provider's own status.
      assert_receive {:response_metadata, %{status: 400}}
    end

    test "is not read from a provider that does not say it that way" do
      owner = self()
      provider = openai(owner, 400, @prompt_too_long)

      assert {:error, reason} = Provider.run(provider, openai_request(), &send(owner, &1))
      refute ProviderError.context_limit?(reason)
    end
  end

  describe "tool call arguments" do
    test "an optional property left null or empty is dropped; required and undeclared ones stay" do
      owner = self()

      arguments =
        JSON.encode!(%{
          "command" => "ls",
          "task_id" => nil,
          "note" => "",
          "label" => "",
          "extra" => nil
        })

      body =
        openai_sse([
          %{
            choices: [
              %{
                index: 0,
                delta: %{
                  tool_calls: [
                    %{
                      index: 0,
                      id: "call-1",
                      type: "function",
                      function: %{name: "fixture_tool", arguments: arguments}
                    }
                  ]
                }
              }
            ]
          },
          %{choices: [%{index: 0, delta: %{}, finish_reason: "tool_calls"}]}
        ])

      provider = openai(owner, 200, body)
      request = openai_request(tools: [FixtureTool])

      assert :ok = Provider.run(provider, request, &send(owner, &1))

      assert_receive {:tool_call, %{name: "fixture_tool", arguments: args}}
      assert args == %{"command" => "ls", "label" => "", "extra" => nil}
    end
  end

  # -- fixtures ----------------------------------------------------------------

  # The correlation a session puts on every request it sends.
  defp session_request(agent_id, opts \\ []),
    do: openai_request(Keyword.put(opts, :context, %{agent_id: agent_id, session_id: "01ROOT"}))

  defp answer, do: openai_sse([%{choices: [text_choice("ok", "stop")]}])

  defp claude_request(opts \\ []) do
    {model, opts} = Keyword.pop(opts, :model, "anthropic:claude-haiku-4-5")

    Request.new(
      model,
      Keyword.merge(
        [system: "Be brief.", entries: [Entry.new(:user, %{"text" => "Say something."})]],
        opts
      )
    )
  end

  defp openai_request(opts \\ []) do
    {model, opts} = Keyword.pop(opts, :model, "openai:gpt-5")

    Request.new(
      model,
      Keyword.merge([entries: [Entry.new(:user, %{"text" => "Say something."})]], opts)
    )
  end

  defp anthropic(owner, status, body, overrides \\ []) do
    url = serve(owner, status, body)

    Adapter.new(
      Keyword.merge(
        [api_key: "fixture-key", api_key_provider: :anthropic, base_url: url, max_retries: 0],
        overrides
      )
    )
  end

  defp openai(owner, status, body, wire_protocol \\ "openai_chat") do
    url = serve(owner, status, body)

    Adapter.new(
      api_key: "fixture-key",
      api_key_provider: :openai,
      max_retries: 0,
      transport_routes: %{
        "openai" => [provider: "openai", base_url: url, wire_protocol: wire_protocol]
      }
    )
  end

  # Codex signs in with a ChatGPT token; these are placeholders the fixture
  # never checks.
  defp codex(owner, body) do
    Adapter.new(
      api_key: "fixture-key",
      api_key_provider: :openai_codex,
      access_token: "fixture-token",
      chatgpt_account_id: "fixture-account",
      base_url: serve(owner, 200, body),
      max_retries: 0
    )
  end

  defp serve(owner, status, body) do
    {url, listener, server} =
      HTTPFixture.server(fn _path, _headers, request_body, socket ->
        send(owner, {:wire, JSON.decode!(request_body)})

        content_type = if status == 200, do: "text/event-stream", else: "application/json"

        :ok =
          :gen_tcp.send(socket, [
            "HTTP/1.1 #{status} OK\r\n",
            "content-type: #{content_type}\r\n",
            "content-length: #{byte_size(body)}\r\n",
            "connection: close\r\n\r\n",
            body
          ])

        :sent
      end)

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listener)
    end)

    url
  end

  defp sse(events) do
    Enum.map_join(events, "", fn event ->
      "event: #{event["type"]}\ndata: #{JSON.encode!(event)}\n\n"
    end)
  end

  defp complete_answer(text) do
    [
      message_start(),
      text_block_start(),
      text_delta(text),
      %{"type" => "content_block_stop", "index" => 0},
      %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => "end_turn"},
        "usage" => %{"output_tokens" => 4}
      },
      %{"type" => "message_stop"}
    ]
  end

  defp message_start do
    %{
      "type" => "message_start",
      "message" => %{
        "id" => "msg_fixture",
        "type" => "message",
        "role" => "assistant",
        "model" => "claude-haiku-4-5",
        "content" => [],
        "stop_reason" => nil,
        "usage" => %{"input_tokens" => 12, "output_tokens" => 1}
      }
    }
  end

  defp text_block_start do
    %{
      "type" => "content_block_start",
      "index" => 0,
      "content_block" => %{"type" => "text", "text" => ""}
    }
  end

  defp text_delta(text) do
    %{
      "type" => "content_block_delta",
      "index" => 0,
      "delta" => %{"type" => "text_delta", "text" => text}
    }
  end

  defp text_choice(text, finish), do: %{index: 0, delta: %{content: text}, finish_reason: finish}

  # `tail` is what ends the stream: `[DONE]` by default, a raw event (an error)
  # instead, or nothing at all.
  defp openai_sse(chunks, tail \\ "[DONE]") do
    body = Enum.map_join(chunks, "", &("data: " <> JSON.encode!(&1) <> "\n\n"))
    if tail, do: body <> "data: " <> tail <> "\n\n", else: body
  end
end
