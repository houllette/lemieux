defmodule Lemieux.Subagent.OrchestrationTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.{Options, Runtime, Tasks}
  alias Lemieux.Extensions.Delegation
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Subagent.{Admission, Delegate}
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Tool
  alias Lemieux.Tools.Read
  alias Lemieux.Tools.Read.OneFile

  defmodule ParentOnly do
    @behaviour Lemieux.Provider

    @impl true
    def validate_model(_state, "test:parent", _tools), do: :ok
    def validate_model(_state, _model, _tools), do: {:error, :unavailable}

    @impl true
    defdelegate run(state, request, emit), to: Lemieux.Providers.Scripted
  end

  @moduletag :tmp_dir
  setup ctx do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Sup, name: runtime})
    store = Store.JSONL.new(Path.join(ctx.tmp_dir, "sessions"))
    opts = [supervisor: runtime, store: store, cwd: ctx.tmp_dir, subscriber: self()]
    %{runtime: runtime, store: store, opts: opts, admission: Sup.subagent_admission(runtime)}
  end

  defp cli(ctx, flags, provider) do
    {:ok, options} = Options.parse(flags ++ ["--bare", "--model", "test:parent"])
    {:ok, parent} = Runtime.start_session(options, ctx.opts ++ [provider: provider])
    parent
  end

  defp visible?(request), do: Enum.any?(request.tools, &(Tool.name(&1) == "subagents"))

  defp turn(parent, prompt) do
    assert {:ok, %{stop_reason: :stop}} = Session.await(parent, prompt)
  end

  defp status(parent), do: Enum.find(Session.tool_status(parent), &(&1.name == "subagents"))

  test "explicit opt-in, default deferral, a direct request and switching on", ctx do
    provider = Scripted.new(List.duplicate(Scripted.complete("ok"), 6))
    explicit = cli(ctx, ~w(--config none --delegate), provider)
    turn(explicit, "Review this change")
    implicit = cli(ctx, ~w(--config none), provider)
    assert %{enabled?: true, deferred_until: 3} = status(implicit)
    turn(implicit, "hello")
    turn(implicit, "Use subagents for the review")
    assert {:ok, _} = Session.enable_tools(implicit, ["subagents"])
    turn(implicit, "Check the assignment")
    assert is_nil(status(implicit)[:deferred_until])
    disabled = cli(ctx, ~w(--config none --no-delegate), provider)
    turn(disabled, "Use subagents")
    assert is_nil(status(disabled))
    assert Enum.map(Scripted.requests(provider), &visible?/1) == [true, false, true, true, false]
  end

  defp lookup do
    %{
      "definition_id" => "repository-scout",
      "kind" => "lookup",
      "objective" => "Find the default in this file",
      "references" => [%{"path" => "config.ex"}],
      "stop_when" => "Return the line defining the default or say it is absent."
    }
  end

  defp review do
    %{
      "definition_id" => "repository-scout",
      "kind" => "review",
      "objective" => "Check cancellation independently",
      "challenge" => "Find a path that loses a terminal result.",
      "stop_when" => "Show the covering test or the missing assertion."
    }
  end

  defp answer(message),
    do: Scripted.complete(JSON.encode!(%{"answer" => message}), usage: %{"cost_usd" => 0.001})

  test "the CLI orchestrates a cheap lookup and a same-model independent review in one batch",
       ctx do
    config = Path.join(ctx.tmp_dir, "lmx.json")
    File.write!(config, JSON.encode!(%{"scout_light_model" => "test:small"}))

    # The first provider call is the real parent calling the actual tool. Both
    # children then draw from the same script in either order.
    child = fn request -> answer(request.model) end

    provider =
      Scripted.new(
        [
          Scripted.tool_call("pair", "subagents", %{"tasks" => [lookup(), review()]}),
          child,
          child,
          Scripted.complete("integrated")
        ],
        estimated_cost_usd: fn request -> if request.model == "test:small", do: 0.01 end
      )

    parent = cli(ctx, ["--config", config], provider)
    turn(parent, "Inspect the change")
    [first, a, b, last] = Scripted.requests(provider)
    assert visible?(first)
    refute visible?(a)
    refute visible?(b)
    [full, cheap] = Enum.sort_by([a, b], & &1.model)
    assert cheap.model == "test:small"
    assert Enum.map(cheap.tools, &Tool.name/1) == ["read"]
    assert cheap.params[:max_tokens] == 8_192
    assert full.model == "test:parent"
    assert is_nil(full.params[:max_tokens])
    assert full.system =~ "independent"

    assert Enum.any?(
             full.entries,
             &String.contains?(to_string(&1.payload["text"]), review()["challenge"])
           )

    [encoded] = for entry <- last.entries, entry.type == :tool_result, do: entry.payload["output"]
    assert %{"results" => [light, normal]} = JSON.decode!(encoded)
    assert {light["answer"], normal["answer"]} == {"test:small", "test:parent"}
    assert light["route"]["reason"] == "bounded_lookup"
    assert normal["route"]["reason"] == "independent_review"
    spawns = entries(ctx, parent, :subagent_spawn)
    assert Enum.map(spawns, & &1["model"]) == ~w(test:small test:parent)
    assert {:ok, %{rows: rows}} = Tasks.snapshot(parent)
    assert length(rows) == 2
    stats = Enum.map(rows, & &1.statistics)
    assert Enum.any?(stats, &(&1 =~ "lookup" and &1 =~ "scout_light_model" and &1 =~ "measured"))
    assert Enum.any?(stats, &(&1 =~ "independent review" and &1 =~ "parent model"))

    assert hd(spawns)["reserved_requests"] == 8
    assert hd(spawns)["reserved_cost_usd"] == 3
    assert hd(spawns)["child_timeout_ms"] == 120_000
    assert List.last(spawns)["reserved_requests"] == 32
    assert Session.budget(parent).requests == 2
    assert Admission.snapshot(ctx.admission).roots[Session.id(parent)].spent_requests == 2
  end

  defp entries(ctx, parent, type) do
    {:ok, entries} = Store.read(ctx.store, Session.id(parent))
    for e <- entries, e.type == type, do: e.payload
  end

  defp tool(ctx, opts) do
    defaults = [model: "test:parent", priced?: false, cwd: ctx.tmp_dir]

    {:ok, harness} =
      Harness.assemble(Harness.new(tools: []), [{Delegation, Keyword.merge(defaults, opts)}])

    [delegate] = harness.tools
    delegate
  end

  test "a one-file lookup must be deliberate and bounded, and a model string grants nothing",
       ctx do
    d = tool(ctx, scout_light_model: "test:small")

    assert {:ok, %{definition: %{model: "test:small", max_turns: 6, max_requests: 8}}} =
             Delegate.request(d, lookup())

    for assignment <- [
          Map.delete(lookup(), "kind"),
          Map.delete(lookup(), "references"),
          Map.delete(lookup(), "stop_when"),
          Map.put(lookup(), "references", [%{"path" => "lib/**"}]),
          Map.put(lookup(), "references", [%{"path" => "~/library"}]),
          Map.put(lookup(), "references", [%{"path" => "../sibling"}]),
          Map.put(lookup(), "references", [%{"path" => "a"}, %{"path" => "b"}]),
          Map.put(lookup(), "objective", String.duplicate("broad", 300)),
          Map.put(lookup(), "acceptance_criteria", ["first", "second"]),
          review()
        ] do
      assert {:ok, %{definition: %{model: "test:parent"}}} =
               Delegate.request(d, Map.put(assignment, "model", "test:untrusted"))
    end

    assert {:error, _} = Delegate.request(d, Map.put(lookup(), "kind", "unknown"))

    assert {:ok, %{definition: %{model: "test:parent"}}} =
             Delegate.request(tool(ctx, []), lookup())

    fixed = tool(ctx, scout_model: "test:fixed", scout_light_model: "test:small")
    assert {:ok, %{definition: %{model: "test:fixed"}}} = Delegate.request(fixed, review())
  end

  test "a direct extension invocation follows the current parent model and refreshes the workspace",
       ctx do
    provider = Scripted.new([answer("found")])

    {:ok, parent} =
      Lemieux.start_session(ctx.opts ++ [model: "test:parent", provider: provider, tools: []])

    delegate = tool(ctx, [])
    assert {:ok, "test:switched"} = Session.set_model(parent, "test:switched")
    assert {:ok, encoded} = Delegate.run(delegate, %{"tasks" => [review()]}, %{session: parent})
    [request] = Scripted.requests(provider)
    assert request.model == "test:switched"
    assert [%{"model" => "test:switched"}] = JSON.decode!(encoded)["results"]
    [spawn] = entries(ctx, parent, :subagent_spawn)
    assert spawn["task"]["snapshot"]["mutable"] == true
  end

  test "a lookup can only read its assigned path and keeps the receipt", ctx do
    File.write!(Path.join(ctx.tmp_dir, "config.ex"), "default 12")
    File.write!(Path.join(ctx.tmp_dir, "elsewhere.txt"), "do not include this")

    provider =
      Scripted.new([
        Scripted.tool_call("other", "read", %{"path" => "elsewhere.txt"}),
        Scripted.tool_call("right", "read", %{"path" => "config.ex"}),
        Scripted.complete(
          ~s({"answer":"12","findings":[{"claim":"12","confidence":"high","evidence":[{"ref":"config.ex","locator":"L1"}]}]})
        )
      ])

    {:ok, parent} =
      Lemieux.start_session(ctx.opts ++ [model: "test:parent", provider: provider, tools: []])

    delegate = tool(ctx, scout_light_model: "test:small")
    assert {:ok, encoded} = Delegate.run(delegate, %{"tasks" => [lookup()]}, %{session: parent})

    assert %{
             "results" => [%{"evidence" => %{"status" => "observed"}}],
             "review" => %{"sources" => [%{"status" => "current"}]}
           } = JSON.decode!(encoded)

    [_, _, last] = Scripted.requests(provider)
    [other, right] = for entry <- last.entries, entry.type == :tool_result, do: entry.payload
    assert other["error"]
    refute other["output"] =~ "do not include this"
    assert right["output"] =~ "default 12"
  end

  test "an unavailable lighter model chooses the bounded parent route before dispatch", ctx do
    {Scripted, state} = provider = Scripted.new([answer("done")])

    {:ok, parent} =
      Lemieux.start_session(
        ctx.opts ++ [model: "test:parent", provider: {ParentOnly, state}, tools: []]
      )

    delegate = tool(ctx, scout_light_model: "test:missing")
    assert {:ok, encoded} = Delegate.run(delegate, %{"tasks" => [lookup()]}, %{session: parent})

    assert [%{"model" => "test:parent", "route" => %{"reason" => "light_unavailable"}}] =
             JSON.decode!(encoded)["results"]

    assert [%{model: "test:parent", tools: [tool]}] = Scripted.requests(provider)
    assert Tool.name(tool) == "read"
  end

  test "a lookup pointing at a directory cannot list its contents", ctx do
    File.mkdir_p!(Path.join(ctx.tmp_dir, "lib"))
    File.write!(Path.join(ctx.tmp_dir, "lib/private.ex"), "text")
    args = %{"path" => "lib"}
    context = %{cwd: ctx.tmp_dir, environment: Lemieux.Environment.local()}

    assert {:error, message} =
             OneFile.run(
               %OneFile{path: "lib"},
               args,
               context
             )

    refute message =~ "private.ex"
    assert {:ok, _} = Read.run(args, context)
  end

  test "two versions of one file have distinct identities", ctx do
    provider =
      Scripted.new(
        List.duplicate(
          [
            Scripted.tool_call("source", "read", %{"path" => "config.ex"}),
            answer("ok")
          ],
          2
        )
        |> Enum.concat()
      )

    {:ok, parent} =
      Lemieux.start_session(ctx.opts ++ [model: "test:parent", provider: provider, tools: []])

    delegate = tool(ctx, [])

    digests =
      for version <- ["FIRST", "SECOND"] do
        File.write!(Path.join(ctx.tmp_dir, "config.ex"), version)

        assert {:ok, encoded} =
                 Delegate.run(delegate, %{"tasks" => [lookup()]}, %{session: parent})

        assert %{"results" => [%{"evidence" => %{"reads" => [%{"sha256" => digest}]}}]} =
                 JSON.decode!(encoded)

        digest
      end

    assert length(Enum.uniq(digests)) == 2
  end

  test "seven one-call scouts only spend seven requests", ctx do
    provider = Scripted.new(List.duplicate(answer("found"), 7))

    {:ok, parent} =
      Lemieux.start_session(ctx.opts ++ [model: "test:parent", provider: provider, tools: []])

    delegate = tool(ctx, [])

    for i <- 1..7 do
      brief = %{"definition_id" => "repository-scout", "objective" => "Check case #{i}"}
      assert {:ok, _} = Delegate.run(delegate, %{"tasks" => [brief]}, %{session: parent})
    end

    assert length(Scripted.requests(provider)) == 7
    root = Admission.snapshot(ctx.admission).roots[Session.id(parent)]
    assert root.spent_requests == 7
    assert root.budget_requests == 2880
  end

  test "workspace models use their own route's price including the named parent", ctx do
    agents =
      for {name, model} <- [
            {"same", "test:parent"},
            {"other", "test:other"},
            {"free", "test:free"}
          ] do
        %Lemieux.Extensions.Workspace.Agent{
          id: name,
          name: name,
          description: "Reviews",
          prompt: "Review",
          model: model,
          path: Path.join(ctx.tmp_dir, name <> ".md")
        }
      end

    provider =
      Scripted.new([],
        estimated_cost_usd: fn request -> if request.model != "test:free", do: 0.01 end
      )

    {:ok, state} = Delegation.init(model: "test:parent", provider: provider, cwd: ctx.tmp_dir)
    harness = Delegation.apply(Harness.new(tools: [], workspace: %{agents: agents}), state)
    [d] = harness.tools
    assert d.definitions["same"].max_cost_usd == 3
    assert d.definitions["other"].max_cost_usd == 3
    assert d.definitions["free"].max_requests == 480
    assert is_nil(d.definitions["free"].max_cost_usd)
  end
end
