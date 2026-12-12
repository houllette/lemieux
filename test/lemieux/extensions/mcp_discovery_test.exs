defmodule Lemieux.Extensions.MCPDiscoveryTest do
  use ExUnit.Case, async: true
  alias Lemieux.Extensions
  alias Lemieux.Extensions.MCPDiscovery
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Tool
  alias Lemieux.Tool.Descriptor

  @moduletag :tmp_dir
  @fixture Path.expand("../../fixtures/mcp_server.py", __DIR__)

  test "discovery exposes selected schemas and executes with the real remote identity", %{
    tmp_dir: dir
  } do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    parent = self()

    audit = fn call, ctx ->
      send(parent, {:policy, call.name, ctx.tool_descriptor["origin"]["type"]})
      :allow
    end

    harness =
      MCPDiscovery.apply(%Harness{tools: [], hooks: [before_tool_call: audit]},
        mode: :auto,
        threshold_bytes: 10
      )

    provider =
      Scripted.new([
        call("mcp_discover", %{"action" => "search", "query" => "  TEXT  echo "}),
        call("fixture__echo", %{"text" => "not enabled"}),
        call("mcp_discover", %{"action" => "enable", "names" => ["fixture__echo"]}),
        call("fixture__echo", %{"text" => "hello"}),
        Scripted.complete("done")
      ])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: provider,
        model: "test:mcp",
        harness: harness,
        subscriber: self(),
        store: JSONL.new(dir),
        mcp_servers: [
          %{
            "name" => "fixture",
            "transport" => "stdio",
            "command" => "python3",
            "args" => [@fixture, "modern"]
          }
        ]
      )

    :ok = Session.prompt(session, "go")
    id = Session.id(session)
    assert_receive {:lemieux, ^id, {:finished, :stop}}, 5_000
    [first, _, _, selected, final] = Scripted.requests(provider)
    assert Enum.map(first.tools, &Tool.name/1) == ["mcp_discover"]
    assert Enum.map(selected.tools, &Tool.name/1) == ["mcp_discover", "fixture__echo"]
    results = Enum.filter(final.entries, &(&1.type == :tool_result))

    assert Enum.any?(
             results,
             &(&1.payload["name"] == "fixture__echo" and &1.payload["error"] == true)
           )

    [search | _] = results

    assert %{"matches" => [%{"name" => "fixture__echo"}], "more" => false} =
             JSON.decode!(search.payload["output"])

    successful = List.last(results)
    assert successful.payload["name"] == "fixture__echo"
    assert successful.payload["output"] =~ "hello"
    assert successful.payload["descriptor_digest"]
    assert_receive {:policy, "fixture__echo", "mcp"}
    [discovery] = harness.tools

    for {query, expected} <- [
          {"echo text", ["fixture__echo"]},
          {"given fixture__", ["fixture__echo"]},
          {"echo nonexistent", []}
        ] do
      assert {:ok, found} =
               MCPDiscovery.run(discovery, %{"action" => "search", "query" => query}, %{
                 session: session
               })

      payload = JSON.decode!(found.model_text)
      assert Enum.map(payload["matches"], & &1["name"]) == expected

      if expected == [] do
        assert [%{"name" => "fixture__echo"}] = payload["near_matches"]
      else
        refute Map.has_key?(payload, "near_matches")
      end
    end

    request = %{selected | tools: Session.catalog(session)}

    assert {:ok, stale} =
             MCPDiscovery.prepare(%{discovery | binding: "new-auth-binding"}, request, %{
               session: session
             })

    refute Enum.any?(stale.tools, &(Tool.name(&1) == "fixture__echo"))
    remote = Enum.find(Session.catalog(session), &(Tool.name(&1) == "fixture__echo"))
    descriptor = Tool.descriptor(remote)

    assert {:deny, _} =
             MCPDiscovery.authorize(discovery, %{}, %{
               session: session,
               tool_descriptor: Descriptor.to_map(%{descriptor | digest: "changed-schema"})
             })
  end

  describe "optional schema recommendations" do
    test "exposes only the recommended name through ordinary authorization, then respects manual disable",
         %{tmp_dir: dir} do
      parent = self()

      suggest = fn request, _ctx, limit ->
        send(parent, {:suggest, limit, Enum.map(request.tools, &Tool.name/1)})
        ["fixture__echo"]
      end

      approve = fn call, _ ->
        send(parent, {:checked, call.name})
        :allow
      end

      harness =
        MCPDiscovery.apply(%Harness{tools: [], hooks: [before_tool_call: approve]},
          selector: suggest,
          max_tools: 1
        )

      provider =
        Scripted.new([
          call("fixture__echo", %{"text" => "real tool"}),
          call("mcp_discover", %{"action" => "enable", "names" => []}),
          Scripted.complete("done")
        ])

      session = session_with(harness, provider, dir, runtime())

      assert {:ok, %{stop_reason: :stop}} = Session.await(session, "Echo some text")
      assert_receive {:suggest, 1, names}
      assert "fixture__echo" in names
      assert_receive {:checked, "fixture__echo"}
      [first, second, last] = Scripted.requests(provider)
      assert Enum.map(first.tools, &Tool.name/1) == ["mcp_discover", "fixture__echo"]

      assert Enum.any?(
               second.entries,
               &(&1.type == :tool_result and &1.payload["output"] =~ "real tool")
             )

      assert Enum.map(last.tools, &Tool.name/1) == ["mcp_discover"]
      refute_receive {:suggest, _, _}, 50
    end

    test "automatic suggestions follow fresh goals but cannot undo a manual clear", %{
      tmp_dir: dir
    } do
      provider = Scripted.new(List.duplicate(Scripted.complete("OK"), 4))

      recipe =
        Extensions.coding("test:mcp", provider,
          delegate: false,
          mcp_discovery: [threshold_bytes: 1]
        )

      {:ok, harness} = Harness.assemble(%Harness{tools: []}, Keyword.values(recipe))
      session = session_with(harness, provider, dir, runtime())
      [tool] = harness.tools

      for goal <- ["Echo this text", "Explain the parser", "Echo this text"] do
        assert {:ok, _} = Session.await(session, goal)
      end

      assert {:ok, _} =
               MCPDiscovery.run(tool, %{"action" => "enable", "names" => []}, %{session: session})

      assert {:ok, _} = Session.await(session, "Echo this text")

      assert [true, false, true, false] ==
               Enum.map(Scripted.requests(provider), fn request ->
                 Enum.any?(request.tools, &(Tool.name(&1) == "fixture__echo"))
               end)
    end

    test "expiry, changed descriptors and a new binding cannot renew an old suggestion", %{
      tmp_dir: dir
    } do
      provider = Scripted.new(List.duplicate(Scripted.complete("OK"), 3))

      recipe =
        Extensions.coding("test:mcp", provider,
          delegate: false,
          mcp_discovery: [threshold_bytes: 1]
        )

      {:ok, harness} = Harness.assemble(%Harness{tools: []}, Keyword.values(recipe))
      session = session_with(harness, provider, dir, runtime())
      [tool] = harness.tools

      old = %{
        "suggested_for" => "old",
        "binding" => tool.binding,
        "expires_at" => System.system_time(:millisecond) + 60_000,
        "selected" => %{"fixture__echo" => "different-digest"}
      }

      for value <- [old, %{old | "binding" => "old-binding"}, %{old | "expires_at" => 0}] do
        {:ok, doc} = Session.document(session, "lemieux.mcp.selection")
        {:ok, _} = Session.put_document(session, "lemieux.mcp.selection", doc.revision, value)
        assert {:ok, _} = Session.await(session, "Echo this text")
        assert {:ok, %{value: ^value}} = Session.document(session, "lemieux.mcp.selection")
      end

      for request <- Scripted.requests(provider) do
        refute Enum.any?(request.tools, &(Tool.name(&1) == "fixture__echo"))
      end
    end

    test "a bad suggestion never partly installs or bypasses manual discovery", %{tmp_dir: dir} do
      runtime = runtime()

      for names <- [
            ["fixture__echo", "fake"],
            ["fixture__echo", "fixture__echo"],
            ["read"],
            :manual
          ] do
        harness = MCPDiscovery.apply(%Harness{tools: []}, selector: fn _, _, _ -> names end)
        provider = Scripted.new([Scripted.complete("done")])
        session = session_with(harness, provider, dir, runtime)
        assert {:ok, _} = Session.await(session, "go")
        [first] = Scripted.requests(provider)
        assert Enum.map(first.tools, &Tool.name/1) == ["mcp_discover"]
        assert {:ok, %{revision: 0}} = Session.document(session, "lemieux.mcp.selection")
      end
    end

    test "auto below the threshold does not consult a selector", %{tmp_dir: dir} do
      harness =
        MCPDiscovery.apply(%Harness{tools: []},
          mode: :auto,
          threshold_bytes: 100_000,
          selector: fn _, _, _ -> flunk("small catalog") end
        )

      provider = Scripted.new([Scripted.complete("done")])
      session = session_with(harness, provider, dir, runtime())
      assert {:ok, %{stop_reason: :stop}} = Session.await(session, "go")
      [first] = Scripted.requests(provider)
      assert "fixture__echo" in Enum.map(first.tools, &Tool.name/1)

      assert_raise ArgumentError, ~r/selector/, fn ->
        MCPDiscovery.apply(%Harness{}, selector: :bad)
      end
    end
  end

  describe "the automatic mode" do
    test "below the threshold offers every schema and leaves discovery out", %{tmp_dir: dir} do
      harness = MCPDiscovery.apply(%Harness{tools: []}, mode: :auto, threshold_bytes: 100_000)

      provider =
        Scripted.new([call("fixture__echo", %{"text" => "direct"}), Scripted.complete("done")])

      session = session_with(harness, provider, dir, runtime())
      :ok = Session.prompt(session, "go")
      id = Session.id(session)
      assert_receive {:lemieux, ^id, {:finished, :stop}}, 5_000

      [first, final] = Scripted.requests(provider)
      names = Enum.map(first.tools, &Tool.name/1)
      assert "fixture__echo" in names
      refute "mcp_discover" in names

      result = Enum.find(final.entries, &(&1.type == :tool_result))
      assert result.payload["output"] =~ "direct"
      refute result.payload["error"]
    end

    test "a host-narrowed catalog uses the same scope for display and calls", %{tmp_dir: dir} do
      harness = narrowed(mode: :auto, threshold_bytes: 350)

      provider =
        Scripted.new([
          call("fixture__echo", %{"text" => "direct"}),
          call("fixture__routed", %{"region" => "EU", "query" => "withheld"}),
          Scripted.complete("done")
        ])

      session = session_with(harness, provider, dir, runtime())
      assert {:ok, _} = Session.await(session, "go")
      assert MCPDiscovery.over_threshold?(Session.catalog(session), 350)
      [first, _, final] = Scripted.requests(provider)
      assert Enum.map(first.tools, &Tool.name/1) == ["fixture__echo"]
      refute Map.has_key?(first.context, :tool_scopes)
      [echo, withheld] = Enum.filter(final.entries, &(&1.type == :tool_result))
      assert echo.payload["output"] =~ "direct"
      refute echo.payload["error"]
      assert withheld.payload["outcome"] == "denied"
    end

    test "manual discovery cannot search or enable tools a host removed", %{tmp_dir: dir} do
      provider =
        Scripted.new([
          call("mcp_discover", %{"action" => "search"}),
          call("mcp_discover", %{"action" => "enable", "names" => ["fixture__routed"]}),
          Scripted.complete("done")
        ])

      session = session_with(narrowed(mode: :on), provider, dir, runtime())
      assert {:ok, _} = Session.await(session, "go")
      [_, _, final] = Scripted.requests(provider)
      [search, enable] = Enum.filter(final.entries, &(&1.type == :tool_result))

      assert %{"matches" => [%{"name" => "fixture__echo"}]} =
               JSON.decode!(search.payload["output"])

      assert enable.payload["error"]
      assert {:ok, %{revision: 0}} = Session.document(session, "lemieux.mcp.selection")
    end

    defp narrowed(opts) do
      narrow = fn request, _context ->
        keep = Enum.filter(request.tools, &(Tool.name(&1) in ["fixture__echo", "mcp_discover"]))
        {:ok, %{request | tools: keep}}
      end

      MCPDiscovery.apply(%Harness{tools: [], hooks: [prepare_next_turn: narrow]}, opts)
    end

    test "above the threshold hides schemas behind discovery", %{tmp_dir: dir} do
      harness = MCPDiscovery.apply(%Harness{tools: []}, mode: :auto, threshold_bytes: 10)
      provider = Scripted.new([Scripted.complete("done")])

      session = session_with(harness, provider, dir, runtime())
      :ok = Session.prompt(session, "go")
      id = Session.id(session)
      assert_receive {:lemieux, ^id, {:finished, :stop}}, 5_000

      [first] = Scripted.requests(provider)
      assert Enum.map(first.tools, &Tool.name/1) == ["mcp_discover"]
    end

    test "off adds nothing, and a context window sets the threshold" do
      assert MCPDiscovery.apply(%Harness{tools: []}, mode: :off) == %Harness{tools: []}

      harness = MCPDiscovery.apply(%Harness{tools: []}, mode: :auto, context_window: 200_000)
      assert [%MCPDiscovery{mode: :auto, threshold_bytes: 80_000}] = harness.tools

      assert_raise ArgumentError, fn ->
        MCPDiscovery.apply(%Harness{tools: []}, mode: :sometimes)
      end
    end
  end

  defp session_with(harness, provider, dir, runtime) do
    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: provider,
        model: "test:mcp",
        harness: harness,
        subscriber: self(),
        store: JSONL.new(dir),
        mcp_servers: [
          %{
            "name" => "fixture",
            "transport" => "stdio",
            "command" => "python3",
            "args" => [@fixture, "modern"]
          }
        ]
      )

    session
  end

  defp runtime do
    runtime = Module.concat(__MODULE__, "Auto#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    runtime
  end

  defp call(name, args),
    do: [
      {:tool_call, %{id: Lemieux.ID.generate(), name: name, arguments: args}},
      {:done, :tool_calls}
    ]
end
