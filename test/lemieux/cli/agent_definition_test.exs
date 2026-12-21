defmodule Lemieux.CLI.AgentDefinitionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lemieux.CLI
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir
  @reviewer Path.expand("../../../examples/agents/pr-review", __DIR__)

  defmodule ReplacePolicy do
    @behaviour Lemieux.Extension
    import Kernel, except: [apply: 2]
    @impl true
    def apply(harness, _opts), do: %{harness | hooks: [], max_requests: 10}
  end

  setup %{tmp_dir: dir} do
    runtime = :"agent_definition_#{System.unique_integer([:positive])}"
    start_supervised!(Supervisor.child_spec({Lemieux.Supervisor, name: runtime}, id: runtime))
    parent = self()

    provider =
      Scripted.new([
        fn request ->
          registry = Lemieux.Supervisor.background_registry(runtime)

          send(
            parent,
            {:watch_processes, Registry.lookup(registry, {:watches, request.context.session_id})}
          )

          Scripted.complete(~s({"summary":"Reviewed","findings":[]}))
        end
      ])

    opts = [
      provider: provider,
      store: JSONL.new(Path.join(dir, "sessions")),
      supervisor: runtime,
      cwd: dir,
      stdin: "example change"
    ]

    %{opts: opts, provider: provider}
  end

  test "reads stdin and uses the selected agent with personal equipment configured", %{
    tmp_dir: dir,
    opts: opts,
    provider: provider
  } do
    config = Path.join(dir, "config.json")

    File.write!(
      config,
      JSON.encode!(%{
        "version" => 1,
        "extensions" => ["unused-extension"],
        "agent_memory" => "project",
        "a2a_peers" => %{"review" => %{"url" => "http://127.0.0.1:9/rpc"}},
        "mcp_servers" => %{"personal" => %{"command" => "unused-mcp-command"}},
        "delegate" => true,
        "max_requests" => 40
      })
    )

    File.chmod!(config, 0o600)
    File.write!(Path.join(dir, "AGENTS.md"), "Ambient guidance")
    opts = Keyword.put(opts, :hooks, prepare_next_turn: fn req, _ctx -> {:ok, req} end)

    assert {:ok, result} = run(["--agent", @reviewer, "--config", config, "-"], opts)
    assert result["structured_result"]["value"] == %{"summary" => "Reviewed", "findings" => []}
    assert result["exit_status"] == 0
    assert [request] = Scripted.requests(provider)
    assert request.tools == []
    refute Map.has_key?(result, "memory")
    refute Index.eligible?(Enum.find(request.entries, &(&1.type == :user)))
    assert request.system =~ "Review the unified diff"
    assert request.system =~ "JSON object"
    refute request.system =~ "Ambient guidance"
    assert Enum.find(request.entries, &(&1.type == :user)).payload["text"] == "example change"
    assert_receive {:watch_processes, []}
    session = Enum.find(request.entries, &(&1.type == :session))
    assert session.payload["harness_assembly"]["limits"]["max_requests"] == 1
  end

  test "declares the tools for this run and treats adjacent files as data", %{
    tmp_dir: dir,
    opts: opts,
    provider: provider
  } do
    definition = Path.join(dir, "reader")
    File.cp_r!(@reviewer, definition)
    path = Path.join(definition, "profile.json")
    profile = path |> File.read!() |> JSON.decode!() |> Map.put("tools", ["read"])
    File.write!(path, JSON.encode!(profile))
    File.write!(Path.join(definition, "reader.exs"), ~S(raise "agent code was loaded"))
    args = ["--agent", definition, "--config", "none"]

    report =
      capture_io(fn -> assert :ok = CLI.run(["explain" | args], opts) end) |> JSON.decode!()

    assert {:ok, _result} = run(args ++ ["-"], opts)
    assert [request] = Scripted.requests(provider)
    assert Enum.map(request.tools, &Lemieux.Tool.name/1) == ["read"]

    assert Enum.map(report["tools"], & &1["name"]) ==
             Enum.map(request.tools, &Lemieux.Tool.name/1)

    assert report["model"] == request.model
  end

  test "a later extension cannot clear host policy or raise the definition cap", ctx do
    hooks = [user_prompt: fn text, _context -> {:rewrite, "checked " <> text} end]
    opts = Keyword.merge(ctx.opts, extensions: [ReplacePolicy], hooks: hooks)
    assert {:ok, _} = run(["--agent", @reviewer, "--config", "none", "-"], opts)
    assert [request] = Scripted.requests(ctx.provider)
    user = Enum.find(request.entries, &(&1.type == :user))
    assert user.payload["text"] == "checked example change"
    assert request.system =~ "conforming to this schema"
    session = Enum.find(request.entries, &(&1.type == :session))
    assert session.payload["harness_assembly"]["limits"]["max_requests"] == 1
  end

  test "only explicit, required project inputs reach a definition and add no tools", ctx do
    state = Path.join(ctx.tmp_dir, "state")
    opts = Keyword.put(ctx.opts, :state_dir, state)
    target = {:project, CLI.AgentMemory.directory(state, ctx.tmp_dir)}
    args = ["--agent", @reviewer, "--config", "none"]
    flags = ~w(--agent-memory project --memory-access read-only --require-recall-key press)

    explain = fn args ->
      capture_io(fn -> assert :ok = CLI.run(["explain" | args], opts) end) |> JSON.decode!()
    end

    assert explain.(args)["agent_memory"] == %{"mode" => "off"}
    report = explain.(args ++ flags)

    assert report["agent_memory"] == %{
             "mode" => "project",
             "access" => "read-only",
             "required" => ["press"],
             "tool" => false
           }

    refute File.exists?(state)
    assert {{:error, _}, _} = run(args ++ flags ++ ["-"], opts)
    assert Scripted.requests(ctx.provider) == []
    assert {:ok, _} = Storage.set(target, "press", "quartz")
    assert {:ok, _} = Storage.set(target, "other", "secret")
    assert {:ok, result} = run(args ++ flags ++ ["-"], opts)
    assert result["memory"]["recalled"] == ["press"]
    assert [%{tools: [], entries: entries}] = Scripted.requests(ctx.provider)
    assert Enum.any?(entries, &(to_string(&1.payload["text"]) =~ "quartz"))
    refute inspect(entries) =~ "secret"
  end

  test "a personal memory default cannot complete a partial grant or bypass a denied lookup",
       ctx do
    config = Path.join(ctx.tmp_dir, "personal.json")
    File.write!(config, JSON.encode!(%{"version" => 1, "agent_memory" => "project"}))
    File.chmod!(config, 0o600)
    opts = Keyword.put(ctx.opts, :state_dir, ctx.tmp_dir)
    target = {:project, CLI.AgentMemory.directory(ctx.tmp_dir, ctx.tmp_dir)}
    assert {:ok, _} = Storage.set(target, "press", "quartz")
    args = ["--agent", @reviewer, "--config", config]
    flags = ~w(--memory-access read-only --require-recall-key press)
    assert {{:error, 2}, _} = run(args ++ flags ++ ["-"], opts)
    deny = fn _call, _ctx -> {:deny, "no memory"} end
    opts = Keyword.put(opts, :hooks, before_tool_call: deny)
    full = args ++ ~w(--agent-memory project) ++ flags
    assert {{:error, _}, result} = run(full ++ ["-"], opts)
    assert result["memory"]["outcome"] == "unauthorized"
    assert Scripted.requests(ctx.provider) == []
  end

  test "named agents inherit no search or memory authority from an enrolled project", ctx do
    config = Path.join(ctx.tmp_dir, "personal.json")
    File.write!(config, JSON.encode!(LemieuxTest.ProjectSearchFixtures.settings()))
    dir = CLI.AgentMemory.directory(ctx.tmp_dir, ctx.tmp_dir)
    assert {:ok, _} = CLI.ProjectMemory.configure(dir, true)
    assert {:ok, _} = Storage.set({:project, dir}, "press", "quartz")

    opts =
      Keyword.merge(ctx.opts,
        state_dir: ctx.tmp_dir,
        memory_encoder: fn _ -> flunk("encoder") end
      )

    assert {:ok, _} = run(["--agent", @reviewer, "--config", config, "-"], opts)
    assert [%{tools: [], entries: entries}] = Scripted.requests(ctx.provider)
    refute inspect(entries) =~ "quartz"
  end

  test "--agent applies only to run and explain" do
    for command <- [:jobs, :tui, :acp] do
      assert {:error, message} = CLI.Options.parse(["--agent", @reviewer], command: command)
      assert message =~ "--agent does not apply"
    end
  end

  test "refuses competing profile, resume, schema and tool flags before inference", %{
    opts: opts,
    provider: provider
  } do
    for args <- [
          ["--agent", @reviewer],
          ["--agent-memory", "project"],
          ["--agent-memory", "project", "--require-recall-key", "setting"],
          ["--output-schema", "also.json"],
          ["--extension-profile", "also.json"],
          ["--system", "override"],
          ["--resume", "old"],
          ["--continue"],
          ["--delegate"],
          ["--project-mcp"],
          ["--extension-dir", @reviewer]
        ] do
      assert {{:error, 2}, result} =
               run(["--agent", @reviewer, "--config", "none"] ++ args ++ ["work"], opts)

      assert is_nil(result["session_id"])
      assert inspect(result["error"]) =~ hd(args)
    end

    assert Scripted.requests(provider) == []
  end

  test "reports the missing definition file before reading stdin", %{tmp_dir: dir, opts: opts} do
    opts = Keyword.put(opts, :stdin, fn -> flunk("invalid definition consumed stdin") end)
    assert {{:error, 2}, result} = run(["--agent", dir, "--config", "none", "-"], opts)
    assert inspect(result["error"]) =~ "profile.json"
  end

  defp run(args, opts) do
    {{status, _errors}, output} =
      with_io(fn ->
        with_io(:stderr, fn -> CLI.run(["run", "--output-format", "json"] ++ args, opts) end)
      end)

    {status, JSON.decode!(output)}
  end
end
