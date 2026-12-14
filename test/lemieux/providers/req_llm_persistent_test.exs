defmodule Lemieux.Providers.ReqLLMPersistentTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Provider, Request, Session, Store, Transcript}
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.TUI
  alias LemieuxTest.HTTPFixture
  alias ReqLLM.Providers.OpenAI

  import Lemieux.TUI.TestSupport, only: [press: 2, type: 2, typed: 1]

  @model "openai:gpt-6.3-astra"

  defmodule Check do
    @moduledoc false
    @behaviour Lemieux.Tool

    @impl true
    def name, do: "check"
    @impl true
    def description, do: "Check the schedule."
    @impl true
    def schema, do: %{"type" => "object", "properties" => %{}}
    @impl true
    def run(_args, _context), do: {:ok, "checked"}
  end

  test "the OpenAI catalog offers new models and persistent reasoning on supported Responses models" do
    provider = Adapter.new(api_keys: %{"openai" => "fixture"})
    catalog = Provider.available_models(provider, scope: :openai)

    for id <- ~w(gpt-6.3-astra gpt-5.6-cyber gpt-5.5-cyber-preview) do
      assert ("openai:" <> id) in catalog
    end

    assert Provider.reasoning_efforts(provider, @model) ==
             ~w(default low medium high xhigh max persistent)

    for spec <- [
          "openai:gpt-6.2-astra",
          "openai_codex:gpt-6.3-astra",
          "anthropic:claude-sonnet-5"
        ] do
      refute "persistent" in Provider.reasoning_efforts(provider, spec)

      assert {:error, {:reasoning_effort_unsupported, ^spec, "persistent", _}} =
               Adapter.request_target(spec, reasoning_effort: "persistent")
    end

    routes = %{"openai" => [provider: "openai", wire_protocol: "openai_chat"]}

    refute "persistent" in Provider.reasoning_efforts(
             Adapter.new(transport_routes: routes),
             @model
           )

    assert {:error, {:reasoning_effort_unsupported, @model, "persistent", _}} =
             Adapter.request_target(@model,
               reasoning_effort: "persistent",
               transport_routes: routes
             )
  end

  test "fixed efforts and the default leave the hosted clock off" do
    for params <- [[], [reasoning_effort: "max"]] do
      assert {:ok, {model, opts}} = Adapter.request_target(@model, [api_key: "fixture"] ++ params)
      assert {:ok, req} = OpenAI.prepare_request(:chat, model, "hello", opts)
      body = JSON.decode!(OpenAI.encode_body(req).body)
      refute body["tools"]
      assert get_in(body, ["reasoning", "effort"]) == params[:reasoning_effort]
      refute get_in(body, ["reasoning", "experimental"])
    end
  end

  @tag :tmp_dir
  test "the session replays ordered Responses items across a tool call and a JSONL fork", %{
    tmp_dir: dir
  } do
    owner = self()
    items = output_items()

    {url, listener, server} =
      HTTPFixture.server(
        fn path, _headers, json, _socket ->
          body = JSON.decode!(json)
          send(owner, {:wire, path, body})

          output =
            if Enum.any?(body["input"], &(&1["type"] == "function_call_output")),
              do: [],
              else: items

          %{status: 200, headers: [{"content-type", "text/event-stream"}], body: stream(output)}
        end,
        requests: 3
      )

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listener)
    end)

    provider =
      Adapter.new(
        api_keys: %{"openai" => "fixture"},
        base_urls: %{"openai" => url},
        max_retries: 0
      )

    runtime = Module.concat(__MODULE__, Runtime)
    start_supervised!({Lemieux.Supervisor, name: runtime})
    store = Store.JSONL.new(dir)

    opts = [
      supervisor: runtime,
      provider: provider,
      store: store,
      system: nil,
      subscriber: self(),
      tools: [Check],
      max_requests: 3
    ]

    assert {:ok, session} = Lemieux.start_session([model: @model] ++ opts)
    id = Session.id(session)
    assert {:ok, tui} = TUI.mount(test_mode: {120, 24}, start: fn -> {:ok, session} end)
    choice = tui |> type("/effort pers") |> press("tab")
    assert typed(choice) == "/effort persistent"
    press(choice, "enter")
    assert Session.snapshot(session).reasoning_effort == "persistent"
    assert :ok = Session.prompt(session, "Check the schedule")
    assert_receive {:wire, "/responses", first}
    assert_persistent(first)
    assert_receive {:wire, "/responses", next}
    assert_persistent(next)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert [%{"role" => "user"} | replay] = next["input"]

    assert replay ==
             items ++
               [
                 %{
                   "type" => "function_call_output",
                   "call_id" => "call_check",
                   "output" => "checked"
                 }
               ]

    assert {:ok, entries} = Store.read(store, id)
    assert [%{payload: %{"name" => "check"}}] = Enum.filter(entries, &(&1.type == :tool_result))
    assert {:ok, fork} = Transcript.fork(store, id)
    assert {:ok, resumed} = Lemieux.resume_session([resume: fork] ++ opts)
    assert Session.snapshot(resumed).reasoning_effort == "persistent"
    assert :ok = Session.prompt(resumed, "Continue")
    assert_receive {:wire, "/responses", continued}
    assert_persistent(continued)
    assert Enum.slice(continued["input"], 1, length(items)) == items
    assert_receive {:lemieux, ^fork, {:finished, :stop}}

    assert {:ok, "openai:gpt-6.2-astra"} = Session.set_model(resumed, "openai:gpt-6.2-astra")
    assert Session.snapshot(resumed).reasoning_effort == "default"

    for {spec, params} <- [
          {@model, []},
          {"openai:gpt-6.2-astra", [reasoning_effort: "persistent"]},
          {"openai_codex:gpt-6.3-astra", [reasoning_effort: "persistent"]}
        ] do
      context = Adapter.context(Request.new(spec, entries: entries, params: params))
      refute Enum.any?(context.messages, & &1.metadata[:responses_replay])
    end
  end

  defp assert_persistent(body) do
    assert body["model"] == "gpt-6.3-astra"
    assert body["reasoning"] == %{"experimental" => %{"persistent" => %{"deadline" => "24h"}}}
    assert body["store"] == false
    assert "reasoning.encrypted_content" in body["include"]
    assert [%{"type" => "function", "name" => "check"}, %{"type" => "clock"}] = body["tools"]
  end

  defp output_items do
    [
      %{"type" => "reasoning_deadline", "deadline" => "2026-12-15T00:00:00Z"},
      %{"type" => "reasoning", "id" => "rs_1", "encrypted_content" => "opaque", "summary" => []},
      %{"type" => "clock_call", "call_id" => "clock_1"},
      %{
        "type" => "clock_call_output",
        "call_id" => "clock_1",
        "output" => "2026-12-14T00:10:00Z"
      },
      %{
        "type" => "function_call",
        "id" => "fc_1",
        "call_id" => "call_check",
        "name" => "check",
        "arguments" => "{}"
      }
    ]
  end

  defp stream(items) do
    events =
      Enum.with_index(items, fn item, i ->
        %{type: "response.output_item.done", item: item, output_index: i}
      end)

    events =
      if items == [], do: [%{type: "response.output_text.delta", delta: "Done"}], else: events

    response = %{id: "r1", status: "completed", model: "gpt-6.3-astra", output: items}

    Enum.map_join(
      events ++ [%{type: "response.completed", response: response}],
      "",
      &("data: " <> JSON.encode!(&1) <> "\n\n")
    )
  end
end
