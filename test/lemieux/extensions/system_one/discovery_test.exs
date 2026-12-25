defmodule Lemieux.Extensions.SystemOne.DiscoveryTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Entry, Request}
  alias Lemieux.Extensions.SystemOne.Decision
  alias Lemieux.Extensions.SystemOne.Inference
  alias Lemieux.MCP.RemoteTool
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.Memory
  alias LemieuxTest.SystemOne, as: Test

  # Allow cold ReqLLM startup while exercising selection through the stub.
  @routing_timeout 10_000

  setup do
    runtime = Module.concat(__MODULE__, "D#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    {:ok, store} = Memory.new()

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Scripted.new([]),
        model: "test:model",
        store: store
      )

    tools =
      for id <- ~w(a b c d e f g h i j k l) do
        %RemoteTool{
          server: "ops",
          name: id,
          description: "Find resource #{id}",
          schema: %{"type" => "object", "description" => "private schema"}
        }
      end

    user = Entry.new(:user, %{"text" => "Who can help with the incident?"})
    request = Request.new("test:model", entries: [user], tools: [Lemieux.Tools.Read | tools])
    client = Test.client()
    on_exit(fn -> Test.close(client) end)
    id = Lemieux.Session.id(session)

    %{
      client: client,
      ctx: %{
        session: session,
        session_id: id,
        root_session_id: id,
        prompt_entry: %{
          id: user.id,
          digest: Lemieux.RequestSnapshot.entry_digest(user),
          authored?: true
        }
      },
      request: request
    }
  end

  defp select(data, mode) do
    Inference.selector(
      mode: mode,
      client: data.client,
      features: [:discovery],
      timeout_ms: @routing_timeout
    )
  end

  test "a rewritten, missing or duplicated prompt cannot release the original text", data do
    [user] = data.request.entries

    for entries <- [[], [%{user | payload: %{"text" => "redacted"}}], [user, user]] do
      assert :manual = select(data, :always).(%{data.request | entries: entries}, data.ctx, 2)
    end

    assert :manual = select(data, :always).(data.request, Map.delete(data.ctx, :prompt_entry), 2)
    assert Test.requests(data.client) == []
  end

  test "a named automatic provider needs one wide decision per committed goal", data do
    pick = Inference.selector(client: data.client, timeout_ms: @routing_timeout)
    scores = Map.new(1..12, &{"tool_#{&1}", {:noul, &1 / 12}})
    Test.stub_sequence(data.client, [{:answers, scores}, {:answers, scores}])
    assert ["ops__l", "ops__k"] = pick.(data.request, data.ctx, 2)
    user = Entry.new(:user, %{"text" => "Which billing records are available?"})
    req = %{data.request | entries: data.request.entries ++ [Entry.new(:assistant, %{}), user]}

    ctx = %{
      data.ctx
      | prompt_entry: %{
          id: user.id,
          digest: Lemieux.RequestSnapshot.entry_digest(user),
          authored?: true
        }
    }

    assert ["ops__l"] = pick.(req, ctx, 1)
    assert ["ops__l"] = pick.(req, ctx, 1)
    assert length(Test.requests(data.client)) == 2
    Test.verify!(data.client)
  end

  test "local matching rejects weak keywords and ties without an external call", data do
    [_, tool | _] = data.request.tools

    tools =
      for n <- 1..2,
          do: %{
            tool
            | name: "list_routes_#{n}",
              description: "List transit routes for region #{n}"
          }

    for goal <- [
          "List public functions",
          "Why does the parser use a list?",
          "Which transit routes?"
        ] do
      assert :manual = local_choice(data, tools, goal)
    end

    assert Test.requests(data.client) == []
  end

  test "a repeated topic and a generic description cannot establish the operation", data do
    [_, tool | _] = data.request.tools

    tools = [
      %{tool | name: "parcel_history", description: "Return the last parcel in transit."},
      %{tool | name: "parcel_status", description: "Return parcel status."}
    ]

    for {goal, selection} <- [
          {"Who handled the last parcel?", :manual},
          {"Find the parcel_history operation", ["ops__parcel_history"]},
          {"Find the parcel status", ["ops__parcel_status"]},
          {"Use the ops server", :manual}
        ] do
      assert local_choice(data, tools, goal) == selection
    end
  end

  test "complete descriptions can disambiguate shared names, but negation and missing concepts decline",
       data do
    [_, tool | _] = data.request.tools

    tools = [
      %{
        tool
        | name: "north_peak",
          description: "Highest measured temperature for the north station"
      },
      %{
        tool
        | name: "north_low",
          description: "Lowest measured temperature for the north station"
      },
      %{
        tool
        | name: "south_peak",
          description: "Highest measured temperature for the south station"
      }
    ]

    for {goal, selection} <- [
          {"Use remote tools. What was the highest temperature for the north station? Return just a number.",
           ["ops__north_peak"]},
          {"Who measured the highest temperature for the north station?", :manual},
          {"Do not look up north_low.", :manual},
          {"Use ops__north_low.", ["ops__north_low"]},
          {"Compare north_low and north_peak.", :manual},
          {"Find the temperature for the north station.", :manual}
        ] do
      assert local_choice(data, tools, goal) == selection
    end
  end

  defp local_choice(data, tools, goal) do
    user = Entry.new(:user, %{"text" => goal})

    ctx = %{
      data.ctx
      | prompt_entry: %{
          id: user.id,
          digest: Lemieux.RequestSnapshot.entry_digest(user),
          authored?: true
        }
    }

    req = %{data.request | tools: tools, entries: [user]}
    Inference.selector([]).(req, ctx, 2)
  end

  test "one wide pass ranks names in stable order and never sends a later query", data do
    opts = [
      client: data.client,
      mode: :batched,
      features: [:wide_discovery],
      timeout_ms: @routing_timeout
    ]

    pick = Inference.selector(opts)
    scores = Map.new(1..12, &{"tool_#{&1}", {:noul, &1 / 12}})
    Test.stub(data.client, scores)
    request = %{data.request | tools: Enum.reverse(data.request.tools)}

    assert pick.(request, data.ctx, 8) == ["ops__l", "ops__k"]
    assert pick.(request, data.ctx, 1) == ["ops__l"]
    assert :manual = Inference.selector(Keyword.put(opts, :mode, :shadow)).(request, data.ctx, 2)

    query =
      Entry.new(:tool_result, %{
        "name" => "mcp_discover",
        "error" => false,
        "arguments" => %{"action" => "search", "query" => "private query"}
      })

    assert :manual = pick.(%{request | entries: request.entries ++ [query]}, data.ctx, 2)
    assert [wire] = Test.requests(data.client)
    body = IO.iodata_to_binary(wire.body)
    assert map_size(JSON.decode!(body)["questions"]) == 12
    assert get_in(JSON.decode!(body), ["state", "tools", "tool_1", "name"]) == "ops__a"
    refute body =~ "private schema"
    Test.verify!(data.client)
  end

  test "wide discovery needs an explicit scored route and never sends a partial catalog", data do
    opts = [client: data.client, mode: :always, features: [:wide_discovery]]
    assert {:error, _} = Inference.init(Keyword.put(opts, :mode, :deterministic))

    assert {:error, _} =
             Inference.init(Keyword.put(opts, :features, [:wide_discovery, :discovery]))

    assert {:error, _} = Inference.init(Keyword.delete(opts, :client))

    [_, one | _] = data.request.tools
    tools = for i <- 1..65, do: %{one | name: "example_#{i}"}
    assert :manual = Inference.selector(opts).(%{data.request | tools: tools}, data.ctx, 2)
    assert Test.requests(data.client) == []
  end

  test "a broad tree screens groups then chooses among their real names only", data do
    Test.stub_sequence(data.client, [
      {:answers, %{"group_1" => {:noul, 0.05}, "group_2" => {:noul, 0.91}}},
      {:answers,
       %{
         "tool_1" => {:noul, 0.86},
         "tool_2" => {:noul, 0.96},
         "tool_3" => {:noul, 0.3},
         "tool_4" => {:noul, 0.1}
       }}
    ])

    assert ["ops__j", "ops__i"] == select(data, :always).(data.request, data.ctx, 8)
    assert ["ops__j"] == select(data, :always).(data.request, data.ctx, 1)
    assert [first, second] = Test.requests(data.client)
    refute IO.iodata_to_binary(first.body) =~ "private schema"
    refute IO.iodata_to_binary(second.body) =~ "ops__a"
    refute IO.iodata_to_binary(second.body) =~ "private schema"
    Test.verify!(data.client)
  end

  test "asides, delegates, unrelated observations and a failed screen make no selection", data do
    pick = select(data, :always)
    assert :manual = pick.(data.request, Map.put(data.ctx, :aside, :summary), 2)
    assert :manual = pick.(data.request, %{session: data.ctx.session}, 2)
    assert Test.requests(data.client) == []

    assert :manual =
             pick.(data.request, Map.merge(data.ctx, %{root_session_id: "x", session_id: "y"}), 2)

    extra = Entry.new(:tool_result, %{"name" => "read", "output" => "private"})

    assert :manual =
             pick.(%{data.request | entries: data.request.entries ++ [extra]}, data.ctx, 2)

    assert Test.requests(data.client) == []
    Test.stub(data.client, %{"group_1" => {:noul, 0.1}, "group_2" => {:noul, 0.12}})
    assert :manual = pick.(data.request, data.ctx, 2)
    assert length(Test.requests(data.client)) == 1
  end

  test "manual search can narrow the pool without sending the search result body", data do
    result =
      Entry.new(:tool_result, %{
        "name" => "mcp_discover",
        "arguments" => %{"action" => "search", "query" => "resource"},
        "error" => false,
        "output" => "private output"
      })

    request = %{
      data.request
      | entries: data.request.entries ++ [result],
        tools: Enum.take(data.request.tools, 3)
    }

    Test.stub(data.client, %{"tool_1" => {:noul, 0.9}, "tool_2" => {:noul, 0.02}})
    assert ["ops__a"] == select(data, :batched).(request, data.ctx, 2)
    assert :manual = select(data, :shadow).(request, data.ctx, 2)

    assert {:ok, %{value: shadow}} =
             Lemieux.Session.document(data.ctx.session, "systemone_inference.discovery")

    assert shadow["suggestions"] == [Decision.digest("ops__a")]
    refute JSON.encode!(shadow) =~ "ops__"
    refute JSON.encode!(shadow) =~ "private"
    assert [one] = Test.requests(data.client)
    refute IO.iodata_to_binary(one.body) =~ "private output"
  end

  test "stop feedback, notification text and deferred answers never become a scoring goal",
       data do
    pick = select(data, :always)

    for attrs <- [
          %{"stop_hook" => true},
          %{"source" => "notification"},
          %{"source" => "question_answer"}
        ] do
      item = Entry.new(:user, Map.put(attrs, "text", "feedback with sensitive details"))

      assert :manual =
               pick.(%{data.request | entries: data.request.entries ++ [item]}, data.ctx, 2)

      assert Test.requests(data.client) == []
    end

    for source <- [:extension_injected, :resumed_history, :aside] do
      ctx = Map.put(data.ctx, :current_input, %{source: source})
      assert :manual = pick.(data.request, ctx, 2)
      assert Test.requests(data.client) == []
    end
  end
end
