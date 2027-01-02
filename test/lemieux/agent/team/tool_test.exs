defmodule Lemieux.Agent.Team.ToolTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Agent.Team.Policy
  alias Lemieux.Extensions.Team.Tool
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Session.Configuration
  alias LemieuxTest.SessionFixtures

  defmodule Reasoning do
    @behaviour Lemieux.Provider
    @impl true
    defdelegate run(agent, request, emit), to: Scripted
    @impl true
    def reasoning_efforts(_, _), do: ~w(low high)
    @impl true
    def validate_model(_, "reasoner:plain", [_ | _]), do: {:error, :tools_unsupported}
    def validate_model(_, _, _), do: :ok
  end

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  setup ctx do
    {parent, _} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir)
    worker = {Scripted, agent} = Scripted.new([Scripted.complete("complete")])

    profiles = %{
      "plain" => %{"model" => "reasoner:plain", "tools" => []},
      "specialist" => %{"model" => "reasoner:small", "tools" => ["read"]},
      "audit" => %{"model" => "reasoner:big", "reasoning_effort" => "high", "independent" => true}
    }

    providers = Map.new(Map.keys(profiles), &{&1, {Reasoning, agent}})
    {:ok, policy} = Policy.new(settings: %{"profiles" => profiles}, providers: providers)

    %{
      parent: parent,
      worker: worker,
      tool: %Tool{role: :lead, policy: policy},
      context: %{session: parent}
    }
  end

  test "a preflight status shows configured mode and live choices without a coordinator", ctx do
    assert :ok = Session.set_delegation_choice(ctx.parent, Policy, "reasoner:small")
    {:ok, policy} = Policy.new(settings: %{"mode" => "swarm"})
    tool = %{ctx.tool | policy: policy}
    assert {:ok, result} = Tool.run(tool, %{"action" => "status"}, ctx.context)

    assert %{
             "status" => "not_started",
             "mode" => "swarm",
             "tasks" => [],
             "members" => [],
             "member_model" => "reasoner:small",
             "lead_model" => lead,
             "next" => next
           } = result.structured_content

    assert lead == Session.delegation_context(ctx.parent).model
    assert next =~ "spawn"
    refute result.metadata["in_progress"]
    assert {:error, :no_team} = Team.lookup(ctx.runtime, Session.id(ctx.parent))
    assert {:error, :no_team} = Team.roster(ctx.parent)
    assert Scripted.requests(ctx.worker) == []
  end

  defp spawn_args(profile, effort) do
    %{
      "action" => "spawn",
      "profile" => profile,
      "task" => "Check the interface",
      "reasoning_effort" => effort
    }
  end

  test "the host effort stays on its chosen route and never overrides a fixed role", ctx do
    opts = [
      settings: %{"member_model" => "lead", "profiles" => ctx.tool.policy.settings["profiles"]},
      providers: ctx.tool.policy.providers,
      member_effort: {"reasoner:small", "low"}
    ]

    assert {:ok, policy} = Policy.new(opts)
    context = %{model: "reasoner:small", provider: ctx.worker}
    assert {:ok, %{effort: "low"}} = Policy.resolve(policy, context, "specialist", false)

    assert {:error, :fixed_reasoning_effort} =
             Policy.resolve(policy, context, "specialist", false, "high")

    assert {:ok, %{effort: "high"}} = Policy.resolve(policy, context, "audit", false)

    assert {:ok, %{effort: "default"}} =
             Policy.resolve(policy, %{context | model: "reasoner:big"}, "specialist", false)

    alternate = Map.put(context, :choices, %{Policy => "auto"})
    assert {:ok, %{effort: "default"}} = Policy.resolve(policy, alternate, "specialist", false)

    assert {:error, :invalid_team_settings} =
             Policy.new(Keyword.put(opts, :member_effort, {"lead", "low"}))
  end

  test "the lead sees available profiles and may choose a supported thinking level on a flexible profile",
       ctx do
    description = Tool.description(ctx.tool)
    assert description =~ "specialist"
    assert description =~ "reasoner:small"
    assert description =~ "high"
    assert description =~ "independent"
    assert "reopen" in Tool.schema(ctx.tool)["properties"]["action"]["enum"]

    assert {:ok, %{structured_content: %{"member" => "member1"}}} =
             Tool.run(ctx.tool, spawn_args("specialist", "low"), ctx.context)

    assert {:ok, _} = Team.command(ctx.parent, %{"action" => "wait"})
    assert [request] = Scripted.requests(ctx.worker)
    assert request.model == "reasoner:small"
    assert request.params[:reasoning_effort] == "low"
    assert request.system =~ "Do not poll"
    assert request.system =~ "wake you"
    assert Enum.map(request.tools, &Lemieux.Tool.name/1) == ["read", "team"]
    assert :ok = Team.stop(ctx.parent)
  end

  test "fixed thinking levels, host tool grants and model routes cannot be broadened by arguments",
       ctx do
    for {arguments, error} <- [
          {spawn_args("audit", "low"), "fixed"},
          {spawn_args("specialist", "extreme"), "unsupported"},
          {spawn_args("unknown", "high"), "unknown_profile"},
          {Map.put(spawn_args("audit", "high"), "model", "new:provider"), "unknown"},
          {Map.put(spawn_args("audit", "high"), "paths", ["a"]), "unknown"}
        ] do
      assert {:error, reason} = Tool.run(ctx.tool, arguments, ctx.context)
      assert reason =~ error
    end

    assert {:error, _} =
             Tool.run(
               ctx.tool,
               spawn_args("audit", "high"),
               Map.put(ctx.context, :offered?, false)
             )

    assert [] == Scripted.requests(ctx.worker)
    assert {:error, :no_team} = Team.lookup(ctx.runtime, Session.id(ctx.parent))
  end

  test "a profile without file tools still needs a route that accepts the team tool", ctx do
    assert {:error, reason} = Tool.run(ctx.tool, spawn_args("plain", "low"), ctx.context)
    assert reason =~ "model_unavailable"
    assert [] == Scripted.requests(ctx.worker)
    assert {:error, :no_team} = Team.lookup(ctx.runtime, Session.id(ctx.parent))
  end

  test "profile selection exposes exact role names separately from model details", ctx do
    names = Tool.schema(ctx.tool)["properties"]["profile"]["enum"]
    assert names == ~w(audit plain researcher reviewer specialist)
    assert Tool.description(ctx.tool) =~ ~s|"specialist" (reasoner:small)|

    assert {:error, hint} =
             Tool.run(ctx.tool, spawn_args("specialist reasoner:small", "low"), ctx.context)

    assert hint =~ "profile name alone"
    assert {:error, :no_team} = Team.lookup(ctx.runtime, Session.id(ctx.parent))

    {:ok, policy} = Policy.new(workspace: [directory: ctx.tmp_dir])
    writer = %Tool{role: :writer, policy: policy}
    assert Tool.schema(writer)["properties"]["profile"]["enum"] == ["writer"]
    refute Map.has_key?(Tool.schema(Tool.peer(self(), false))["properties"], "profile")
  end

  test "a follow-up needs a fresh task id and reopening requires a previous session", ctx do
    assert {:ok, %{structured_content: %{"member" => name, "task_id" => id}}} =
             Tool.run(ctx.tool, spawn_args("specialist", "low"), ctx.context)

    assert {:ok, _} = Team.command(ctx.parent, %{"action" => "wait"})
    next = %{"action" => "assign", "name" => name, "task" => "Follow up"}
    assert {:error, duplicate} = Tool.run(ctx.tool, Map.put(next, "task_id", id), ctx.context)
    assert duplicate =~ "Omit task_id"
    assert {:error, unavailable} = Tool.run(ctx.tool, %{next | "action" => "reopen"}, ctx.context)
    assert unavailable =~ "assign"
    assert {:ok, %{"tasks" => [%{"id" => ^id}]}} = Team.snapshot(ctx.parent)
    assert :ok = Team.stop(ctx.parent)
  end

  test "an unrecognized recipient points to the roster without delivering to a guessed name",
       ctx do
    assert {:ok, %{structured_content: %{"member" => "member1"}}} =
             Tool.run(ctx.tool, spawn_args("specialist", "low"), ctx.context)

    assert {:ok, _} = Team.command(ctx.parent, %{"action" => "wait"})
    attrs = %{"action" => "message", "text" => "Check this", "to" => "specialist"}
    assert {:error, hint} = Tool.run(ctx.tool, attrs, ctx.context)
    assert hint =~ "unknown_member"
    assert hint =~ "status"

    assert {:ok, %{"messages" => [%{"from" => "member1", "kind" => "result"}]}} =
             Team.snapshot(ctx.parent)

    assert :ok = Team.stop(ctx.parent)
  end

  test "a direct message with a topic is rejected with a targeted correction", ctx do
    attrs = %{"action" => "message", "text" => "Which state?", "to" => "qa", "topic" => "team"}

    for args <- [attrs, Map.put(attrs, "question", "extra field")] do
      assert {:error, hint} = Tool.run(ctx.tool, args, ctx.context)
      assert hint =~ "remove topic"
      assert hint =~ "remove to"
    end

    assert {:error, :no_team} = Team.lookup(ctx.runtime, Session.id(ctx.parent))
  end

  test "the advertised wait range and correction match the coordinator", ctx do
    assert %{"minimum" => 0, "maximum" => 90_000} =
             Tool.schema(ctx.tool)["properties"]["timeout_ms"]

    assert {:ok, _} = Tool.run(ctx.tool, spawn_args("audit", "high"), ctx.context)
    wait = %{"action" => "wait", "timeout_ms" => 120_000}
    assert {:error, hint} = Tool.run(ctx.tool, wait, ctx.context)
    assert hint =~ "90000"

    assert {:error, fields} =
             Tool.run(ctx.tool, %{"action" => "wait", "seconds" => 30}, ctx.context)

    assert fields =~ "timeout_ms"
    refute fields =~ "spawn"
    assert {:ok, _} = Tool.run(ctx.tool, Map.delete(wait, "timeout_ms"), ctx.context)
    assert :ok = Team.stop(ctx.parent)
  end

  test "a misplaced writer action points back to the right tool without starting more work",
       ctx do
    writer = %{ctx.tool | role: :writer}

    for action <- ~w(wait status review) do
      args = %{"action" => action, "name" => "data"}
      assert {:error, hint} = Tool.run(writer, args, ctx.context)
      assert hint =~ "team tool with action #{action}"
      refute hint =~ "Start with action spawn"
    end

    assert {:error, integration} = Tool.run(ctx.tool, %{"action" => "integrate"}, ctx.context)
    assert integration =~ "team_write"
    assert integration =~ "digests"
    assert {:error, :no_team} = Team.lookup(ctx.runtime, Session.id(ctx.parent))
  end

  test "small output limits never turn a successful mutation into a retry instruction", ctx do
    args = spawn_args("audit", "high")
    assert {:ok, result} = Tool.run(ctx.tool, args, Map.put(ctx.context, :tool_output_bytes, 36))
    assert byte_size(result.model_text) <= 36
    assert result.structured_content["recorded"]

    assert {:ok, %{"members" => [%{"status" => "idle"}]}} =
             Team.command(ctx.parent, %{"action" => "wait"})

    assert [_] = Scripted.requests(ctx.worker)
    assert :ok = Team.stop(ctx.parent)
  end

  test "a retained role has a fresh turn allowance per assignment and an independent request limit" do
    assert {:ok, policy} = Policy.new([])
    assert policy.settings["max_turns"] == Configuration.defaults().max_turns
    assert policy.settings["max_requests"] == 2_000
    assert policy.settings["max_tasks"] == 128
    assert policy.settings["timeout_ms"] == :timer.hours(24)
    assert policy.settings["max_wakes"] == 12
    context = %{model: "test:lead", provider: Scripted.new([], estimated_cost_usd: 0.1)}
    assert {:ok, spec} = Policy.resolve(policy, context, "researcher", false)
    assert spec.cost == nil
    assert spec.turns == 400
    assert spec.requests == 2_000

    limits = %{"max_turns" => 2, "max_requests" => 80, "max_cost_usd" => 5}
    settings = %{"max_turns" => 4, "profiles" => %{"researcher" => limits}}
    {:ok, bounded} = Policy.new(settings: settings)

    assert {:ok, %{turns: 2, requests: 80, cost: 5}} =
             Policy.resolve(bounded, context, "researcher", false)

    assert {:ok, %{turns: 4}} = Policy.resolve(bounded, context, "reviewer", false)
  end

  test "malformed roles, ceilings, tools and host configuration fail at assembly" do
    invalid = [
      %{"max_members" => 0},
      %{"max_active" => 1.0},
      %{"timeout_ms" => 86_400_001},
      %{"max_requests" => 0},
      %{"max_turns" => 0},
      %{"max_tasks" => 129},
      %{"profiles" => %{"writer" => %{"max_turns" => 0}}},
      %{"max_wakes" => -1},
      %{"mode" => "free"},
      %{"typo" => 1},
      %{"profiles" => %{"lead" => %{}}},
      %{"profiles" => %{"writer" => %{"tools" => []}}},
      %{"profiles" => %{"reviewer" => %{"independent" => false}}},
      %{"profiles" => %{"researcher" => %{"writer" => true}}},
      %{"profiles" => %{"a" => %{"model" => "unqualified"}}},
      %{"profiles" => %{"a" => %{"tools" => ["bash"]}}},
      %{"profiles" => %{"a" => %{"credentials" => "ignored"}}},
      %{"profiles" => %{"a" => %{"max_cost_usd" => -1}}}
    ]

    for settings <- invalid,
        do: assert({:error, :invalid_team_settings} == Policy.new(settings: settings))

    assert {:error, :invalid_team_settings} = Policy.new(providers: [])
    assert {:error, :invalid_team_settings} = Policy.new(workspace: [directory: ""])
    assert {:error, :invalid_team_settings} = Policy.new(authorize: :allow)

    assert {:ok, %{workspace: nil}} =
             Policy.new(workspace: [directory: "/tmp"], settings: %{"writers" => false})
  end
end
