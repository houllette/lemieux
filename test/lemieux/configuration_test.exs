defmodule Lemieux.ConfigurationTest do
  @moduledoc """
  The guard against one bug, which has now been written twice.

  A session's configuration lives in three places that have to agree: what
  `Lemieux.Session` records, what it restores, and what a command passes. Miss
  the third and a resumed session is configured with the *command's* defaults
  instead of its own — which is how a session deliberately given fewer tools
  got them all back by being resumed, and how it happened again the moment the
  interactive host started equipping sessions with `ask_user`.

  These tests are driven by `Lemieux.Session.restored_keys/0` rather than by a
  list written out here, so adding a part of a session's configuration makes
  them fail until somebody says what a resume does with it.
  """

  use ExUnit.Case, async: true

  alias Lemieux.CLI
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Store.JSONL
  alias Lemieux.Tools

  @moduletag :tmp_dir

  # lmx's catalog for a new session: the library's four, the search tools
  # beside `read`, the plan tool and configured public browser tools.
  @lmx_tools ~w(read grep glob write edit bash todo browser_open browser_snapshot browser_act
                browser_wait browser_screenshot browser_verify browser_close)
  @lmx_catalog [
    Lemieux.Tools.Read,
    Lemieux.Tools.Grep,
    Lemieux.Tools.Glob,
    Lemieux.Tools.Write,
    Lemieux.Tools.Edit,
    Lemieux.Tools.Bash,
    Lemieux.Extensions.Planning.Tool
  ]

  # What the transcript will say, and the field of the request where it should
  # show up. A configuration key missing from here is the failure this module
  # exists to cause.
  @observable %{
    disabled_tools: {"disabled_tools", ["read"], :tools},
    model: {"model", "test:recorded-model", :model},
    params: {"params", %{"temperature" => 0.35}, {:params, :temperature}},
    reasoning_effort: {"reasoning_effort", "high", {:params, :reasoning_effort}},
    system: {"system", "a recorded system prompt", :system},
    tools: {"tools", ["Elixir.Lemieux.Tools.Read"], :tools}
  }

  # `tools` and `disabled_tools` deliberately share this observation: restoring
  # either one without the other produces a different request catalog.
  @expected %{disabled_tools: [], params: 0.35, tools: []}

  @recorded_only %{
    mcp_servers:
      {"mcp_servers",
       [%{"name" => "recorded", "transport" => "stdio", "command" => "definitely-not-real"}]}
  }

  setup %{tmp_dir: tmp_dir} do
    %{
      store: JSONL.new(tmp_dir),
      tmp_dir: tmp_dir,
      supervisor: :"lemieux_configuration_test_#{System.unique_integer([:positive])}"
    }
  end

  describe "every part of a session's configuration" do
    test "the persisted keys exactly match the public contract, including optional assembly",
         ctx do
      start_supervised!({Lemieux.Supervisor, name: ctx.supervisor})

      for assembly <- [nil, %{"version" => 1}] do
        {:ok, session} =
          Lemieux.start_session(
            supervisor: ctx.supervisor,
            provider: Scripted.new([]),
            store: ctx.store,
            model: "test:recording",
            harness_context: %{"assembly" => assembly}
          )

        id = Session.id(session)
        assert {:ok, [%Entry{type: :session, payload: payload}]} = Store.read(ctx.store, id)

        expected =
          if assembly,
            do: Session.configuration_keys(),
            else: Session.configuration_keys() -- [:harness_assembly]

        assert Enum.sort(Map.keys(payload)) == Enum.sort(Enum.map(expected, &Atom.to_string/1))
        assert payload["harness_assembly"] == assembly
        :ok = GenServer.stop(session)
      end
    end

    test "the restoration policy covers exactly the keys the session restores" do
      restored = Session.restored_keys()
      assert restored -- Session.configuration_keys() == []
      assert Enum.sort(restored) == Enum.sort(Map.keys(@observable) ++ Map.keys(@recorded_only))
    end
  end

  defp resume_request(context, flags, opts \\ []) do
    :ok = Store.append(context.store, "recorded", [Entry.new(:session, recorded_config())])
    defaults = [store: context.store, supervisor: context.supervisor]

    options =
      defaults
      |> Keyword.merge(opts)
      |> Keyword.put_new_lazy(:provider, fn -> Scripted.new([[{:done, :stop}]]) end)

    args =
      ["run", "--resume", "recorded"] ++ flags ++ ["carry on", "--sessions-dir", context.tmp_dir]

    capture(fn -> assert :ok = CLI.run(args, options) end)
    assert [request] = Scripted.requests(options[:provider])
    request
  end

  describe "a resumed session" do
    # The one that would have caught both bugs: the CLI is asked to resume with
    # no flags at all, and every part of the configuration must come from the
    # transcript rather than from the command's own defaults.
    test "takes its whole configuration from the transcript, not from the command",
         context do
      request = resume_request(context, [])

      # Some settings (such as MCP servers) never appear on the request. A
      # change to any of them would record a second configuration entry.
      assert {:ok, entries} = Store.read(context.store, "recorded")
      assert Enum.count(entries, &(&1.type == :session)) == 1

      for key <- Session.restored_keys(), Map.has_key?(@observable, key) do
        {_json_key, recorded, field} = Map.fetch!(@observable, key)
        expected = Map.get(@expected, key, recorded)
        actual = observed(request, field)

        assert actual == expected,
               "resuming did not restore #{key}: the transcript said #{inspect(expected)}, " <>
                 "the request used #{inspect(actual)}"
      end
    end

    test "still takes an explicit flag over what the transcript recorded", context do
      request = resume_request(context, ["--model", "test:asked-for"])
      assert request.model == "test:asked-for"
    end

    test "an explicit --elixir replaces the transcript's built-in tools", context do
      request = resume_request(context, ["--elixir"], tools: Tools.default())
      assert request.tools == [Lemieux.Tools.Eval]
    end

    test "an explicit --delegate re-supplies runtime definitions", context do
      parent = self()

      provider =
        Scripted.new([
          fn _request ->
            [{_id, session, _kind, _modules}] =
              context.supervisor
              |> Lemieux.Supervisor.session_supervisor()
              |> DynamicSupervisor.which_children()

            send(parent, {:resumed_tools, Session.tools(session)})
            [{:done, :stop}]
          end
        ])

      request = resume_request(context, ["--delegate"], provider: provider)
      assert Enum.map(request.tools, &Lemieux.Tool.name/1) == ["subagents"]
      assert_received {:resumed_tools, configured}
      assert Enum.map(configured, &Lemieux.Tool.name/1) == ["read", "subagents"]
    end

    test "interactive resume does not leak the first session's tool-profile flags" do
      assert {:ok, options} = Options.parse(["--elixir", "--delegate"])
      resumed = Runtime.resume_options(options, "another-session")

      assert resumed.elixir
      assert resumed.delegate
      refute Keyword.has_key?(resumed.given, :elixir)
      refute Keyword.has_key?(resumed.given, :delegate)
    end
  end

  describe "a new session" do
    # The other half: withholding configuration from a resume must not turn
    # into withholding it from a session that has no transcript to take it from.
    test "is configured by the command, because there is nothing to be faithful to",
         context do
      provider = Scripted.new([[{:done, :stop}]])

      capture(fn ->
        CLI.run(
          ["run", "--model", "test:asked-for", "hello", "--sessions-dir", context.tmp_dir],
          store: context.store,
          provider: provider,
          supervisor: context.supervisor
        )
      end)

      assert [request] = Scripted.requests(provider)
      assert request.model == "test:asked-for"

      assert request.tools
             |> Enum.map(&without_tracking/1)
             |> Enum.filter(&(&1 in Tools.default())) == Tools.default()
    end

    test "--elixir replaces an interactive host's default tools too", context do
      offered =
        configured(context, ["--elixir"], default_tools: Tools.default() ++ [Tools.AskUser])

      assert Enum.map(offered, &Lemieux.Tool.name/1) == ~w(elixir subagents)
    end

    # `lmx` supplies delegation unless told not to, which the library does not:
    # `Tools.default/0` is still the four. See `Lemieux.CLI.Options`.
    test "delegation includes Teams and scoped writers in this Git checkout by default",
         context do
      assert Enum.map(configured(context, []), &Lemieux.Tool.name/1) ==
               @lmx_tools ++ ~w(team team_write subagents)
    end

    test "--no-delegate leaves lmx's catalog without the scout", context do
      tools = configured(context, ["--no-delegate"])
      {modules, browser} = Enum.split(tools, length(@lmx_catalog))
      assert Enum.map(modules, &without_tracking/1) == @lmx_catalog
      assert Enum.map(tools, &Lemieux.Tool.name/1) == @lmx_tools

      for action <- browser do
        assert %Lemieux.Extensions.Browser.Actions{config: %{origins: :public, engine: :blood}} =
                 action
      end

      assert %Lemieux.Tool.Override{tool: Tools.Bash, digest: "lemieux-native-background-v2"} =
               Enum.find(tools, &(Lemieux.Tool.name(&1) == "bash"))

      refute "subagents" in Enum.map(tools, &Lemieux.Tool.name/1)
    end

    # The mode narrows what the parent may run, not who it may ask. A scout
    # that reads the tree and reports back is the one thing an Elixir-only
    # session cannot cheaply do for itself.
    test "--elixir keeps delegation, and --no-delegate still takes it away", context do
      assert Enum.map(configured(context, ["--elixir"]), &Lemieux.Tool.name/1) ==
               ~w(elixir subagents)

      assert configured(context, ["--elixir", "--no-delegate"]) == [Lemieux.Tools.Eval]
    end

    # `Lemieux.Session` refuses a request it cannot price against a cost cap,
    # and `Lemieux.Providers.ReqLLM.estimate_cost/2` returns nil for every
    # Ixway request by design — so a dollar-bounded child on a quota route
    # stopped before its first request and came back `budget_exhausted` with
    # an empty answer, every time. The bound has to be one the route enforces.
    test "a child is bounded in requests when the route cannot price one", context do
      delegate = List.last(configured(context, []))

      assert Lemieux.Tool.name(delegate) == "subagents"
      scout = delegate.definitions["repository-scout"]

      assert scout.max_cost_usd == nil
      assert scout.max_requests == 480

      # Above the definition's turn default on purpose, so a child that runs
      # long stops on turns and says so, rather than on a budget.
      assert scout.max_requests > scout.max_turns
    end

    # The output bound exists only to keep the cost gate's pre-request estimate
    # under the child cap. On a route with no gate it does no work and active
    # harm: `max_tokens` becomes `max_completion_tokens` on a reasoning model,
    # reasoning spends it first, and the child truncates before it answers.
    # Measured on one scout with the cap as the only difference: 1153 output
    # tokens and a structured answer became 270 and "stopped after 6 turns".
    test "an unpriced child is not given an output bound it has no gate for", context do
      delegate = List.last(configured(context, []))

      opts =
        delegate.options[:child_options].(%{definition: delegate.definitions["repository-scout"]})

      assert get_in(opts, [:params, :max_tokens]) == nil
    end

    test "a priced child keeps the bound its gate needs", context do
      delegate = List.last(configured(context, [], estimated_cost_usd: 0.001))

      opts =
        delegate.options[:child_options].(%{definition: delegate.definitions["repository-scout"]})

      assert get_in(opts, [:params, :max_tokens]) == 8_192
    end

    test "and in dollars when it can", context do
      delegate = List.last(configured(context, [], estimated_cost_usd: 0.001))

      scout = delegate.definitions["repository-scout"]

      assert scout.max_cost_usd == 3.0
      assert scout.max_requests == nil
    end

    test "--delegate immediately exposes one bounded repository scout", context do
      offered = configured(context, ["--delegate"])

      assert Enum.map(offered, &Lemieux.Tool.name/1) ==
               @lmx_tools ++ ~w(team team_write subagents)

      delegate = List.last(offered)
      assert Map.keys(delegate.definitions) == ["repository-scout"]

      assert delegate.definitions["repository-scout"].tools ==
               [
                 Lemieux.Tools.Read,
                 Lemieux.Tools.Grep,
                 Lemieux.Tools.Glob,
                 Lemieux.Tools.ReadOnlyBash
               ]

      assert delegate.definitions["repository-scout"].model == "test:model"
    end

    # `--bare`: `lmx run` now loads the workspace for a new session, and the
    # workspace's `skill` tool — and this repository's own instructions, since
    # the suite runs here — are not what these tests pin. The catalog and the
    # scout are; the workspace default is covered in `Lemieux.CLITest`.
    defp configured(context, flags, runtime_opts \\ []) do
      {provider_opts, runtime_opts} = Keyword.split(runtime_opts, [:estimated_cost_usd])
      parent = self()

      provider =
        Scripted.new(
          [
            fn request ->
              [{_id, session, _kind, _modules}] =
                context.supervisor
                |> Lemieux.Supervisor.session_supervisor()
                |> DynamicSupervisor.which_children()

              tools = Session.tools(session)

              deferred =
                if "--delegate" in flags, do: ["glob"], else: ["glob", "delegate", "subagents"]

              expected_visible = Enum.reject(tools, &(Lemieux.Tool.name(&1) in deferred))

              assert request.tools == expected_visible
              send(parent, {:configured_tools, tools})
              [{:done, :stop}]
            end
          ],
          provider_opts
        )

      capture(fn ->
        CLI.run(
          ["run", "--bare", "hello", "--model", "test:model", "--sessions-dir", context.tmp_dir] ++
            flags,
          Keyword.merge(
            [store: context.store, provider: provider, supervisor: context.supervisor],
            runtime_opts
          )
        )
      end)

      assert [_request] = Scripted.requests(provider)
      assert_received {:configured_tools, tools}
      tools
    end
  end

  defp recorded_config do
    @observable
    |> Map.new(fn {_key, {json_key, value, _field}} -> {json_key, value} end)
    |> Map.merge(Map.new(@recorded_only, fn {_key, {json_key, value}} -> {json_key, value} end))
    # Matching the directory the test runs in on purpose. `cwd` is recorded and
    # deliberately not restored, so resuming somewhere else really does change
    # the configuration and really should be recorded — which would drown out
    # what these tests are asking about.
    |> Map.put("cwd", File.cwd!())
  end

  defp capture(fun) do
    ExUnit.CaptureIO.capture_io(fn -> ExUnit.CaptureIO.capture_io(:stderr, fun) end)
  end

  defp observed(request, {:params, key}), do: Keyword.fetch!(request.params, key)
  defp observed(request, field), do: Map.fetch!(request, field)

  defp without_tracking(%Lemieux.Tool.Override{
         tool: tool,
         digest: "lemieux-native-background-v2"
       }),
       do: tool

  defp without_tracking(tool), do: tool
end
