defmodule Lemieux.CLI.AgentMemoryTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lemieux.CLI
  alias Lemieux.CLI.{AgentMemory, Options, Runtime, TUI}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "repo")
    File.mkdir_p!(Path.join(work, ".git"))
    config = Path.join(dir, "personal.json")
    File.write!(config, JSON.encode!(%{"version" => 1}))
    File.chmod!(config, 0o600)
    state = Path.join(dir, "state")
    supervisor = :"lmx_agent_memory_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: supervisor})

    %{
      state: state,
      work: work,
      config: config,
      runtime: [
        personal?: false,
        cwd: work,
        state_dir: state,
        supervisor: supervisor,
        store: JSONL.new(Path.join(dir, "sessions")),
        stdin_terminal?: true
      ]
    }
  end

  test "interactive sessions get local continuity, unattended runs stay bare and grants stay explicit",
       ctx do
    assert {:ok, %{host: %{agent_memory: :session}}} =
             Options.parse(["--config", ctx.config], command: :tui)

    for cmd <- [:run, :jobs, :acp] do
      assert {:ok, %{host: %{agent_memory: :off}}} =
               Options.parse(["--config", ctx.config], command: cmd)
    end

    assert {:ok, %{host: %{agent_memory: :off}}} =
             Options.parse(~w(--config none --agent-memory off), command: :tui)

    for args <- [
          ~w(--memory-auto),
          ~w(--memory-embedder bogus),
          ~w(--agent-memory project --memory-embedder x:cloud)
        ] do
      assert {:error, _} = Options.parse(["--config", "none" | args], command: :run)
    end

    assert {:ok, opt} =
             Options.parse(
               [
                 "--config",
                 ctx.config
                 | ~w(--agent-memory project --memory-embedder all-minilm:22m --memory-auto)
               ],
               command: :run
             )

    assert {:ok, {_, spec}} = AgentMemory.spec(opt, [], %{cwd: ctx.work, new?: true}, false)
    assert spec[:automatic_recall] and spec[:embedder].id =~ "all-minilm"
  end

  test "the config enables both hosts, an explicit off wins, and explain creates no memory",
       ctx do
    File.write!(ctx.config, JSON.encode!(%{"version" => 1, "agent_memory" => "project"}))

    for command <- [:run, :tui, :explain] do
      assert {:ok, %{host: %{agent_memory: :project}}} =
               Options.parse(["--config", ctx.config], command: command)
    end

    opts = Keyword.put(ctx.runtime, :provider, Scripted.new([]))
    argv = ["explain", "--config", ctx.config, "--no-sandbox", "--model", "test:model"]

    report =
      capture_io(fn -> assert CLI.run(argv ++ ["--recall-key", "export.format"], opts) == :ok end)
      |> JSON.decode!()

    assert Enum.any?(report["tools"], &(&1["name"] == "agent_memory"))

    assert report["diagnostics"]["agent_memory"] == %{
             "mode" => "project",
             "recall_keys" => ["export.format"],
             "access" => "read-write",
             "required" => false,
             "max_bytes" => 16_384,
             "timeout_ms" => 150
           }

    refute File.exists?(Path.join(ctx.state, "agent-memory"))

    plain =
      capture_io(fn -> assert CLI.run(argv ++ ["--agent-memory", "off"], opts) == :ok end)
      |> JSON.decode!()

    refute Enum.any?(plain["tools"], &(&1["name"] == "agent_memory"))
    refute inspect(plain["extensions"]) =~ "AgentMemory"
    File.write!(ctx.config, JSON.encode!(%{"version" => 1, "agent_memory" => true}))
    assert {:error, error} = Options.parse(["--config", ctx.config])
    assert error =~ "agent_memory"
  end

  test "recall grants reject invalid or ambiguous selections", ctx do
    for args <- [
          ["--agent-memory", "forever"],
          ~w(--agent-memory project --recall-key first --require-recall-key second),
          ~w(--agent-memory project --memory-access write-only),
          ~w(--agent-memory project --memory-max-bytes 65537),
          ~w(--agent-memory project --memory-timeout-ms 0),
          ["--agent-memory", "off", "--recall-key", "one"],
          ["--agent-memory", "session", "--recall-key", "one"],
          ["--agent-memory", "project", "--recall-key", "Bad"],
          ["--agent-memory", "project", "--recall-key", "same", "--recall-key", "same"],
          ["--agent-memory", "project" | Enum.flat_map(1..9, &["--recall-key", "key#{&1}"])]
        ] do
      assert {:error, _} = Options.parse(["--config", "none" | args], command: :run)
    end

    argv = ["--config", ctx.config, "--agent-memory", "project", "--recall-key", "export.format"]
    assert {:ok, opts} = Options.parse(argv)
    assert {:error, replacement} = Runtime.standard_tools(opts, tools: [])
    assert replacement =~ "replacement tool catalog"

    File.write!(
      ctx.config,
      JSON.encode!(%{"version" => 1, "disabled_extensions" => ["agent_memory"]})
    )

    assert {:ok, disabled} = Options.parse(argv)
    assert {:error, withheld} = Runtime.standard_tools(disabled, [])
    assert withheld =~ "disabled"
  end

  test "the real run records a project decision and a separate run selects it by key", ctx do
    excerpt = "Use JSON Lines for all exports."

    args = %{
      "action" => "record",
      "lifetime" => "project",
      "key" => "export.format",
      "excerpt" => excerpt
    }

    first =
      Scripted.new([
        Scripted.tool_call("record", "agent_memory", args),
        Scripted.complete("Saved.")
      ])

    run(ctx, ["--agent-memory", "project"], first, excerpt)
    path = AgentMemory.directory(ctx.state, ctx.work)
    assert {:ok, %{"excerpt" => ^excerpt}} = Storage.recall({:project, path}, "export.format")

    second = Scripted.new([Scripted.complete("Ready.")])

    run(
      ctx,
      ["--agent-memory", "project", "--recall-key", "export.format"],
      second,
      "Run the next export."
    )

    assert [request] = Scripted.requests(second)

    assert Enum.any?(
             request.entries,
             &(&1.payload["source"] == "source_memory" and
                 String.contains?(&1.payload["text"], excerpt))
           )

    plain = Scripted.new([Scripted.complete("Ready.")])
    run(ctx, ["--agent-memory", "project"], plain, "Run the next export.")
    assert [request] = Scripted.requests(plain)
    refute Enum.any?(request.entries, &(&1.payload["source"] == "source_memory"))
  end

  test "standard TUI wraps compaction once and leaves headless opt-outs without tools", ctx do
    opts = Keyword.put(ctx.runtime, :provider, Scripted.new([]))
    flags = ~w(--config none --no-sandbox --model test:model)
    assert {:ok, options} = Options.parse(flags, command: :tui)
    assert {:ok, prepared} = Runtime.prepare(options, opts)

    assert {Lemieux.Extensions.Continuity.Strategy, %{policy: %{focus: :local}}} =
             prepared.harness.compaction

    assert Enum.count(prepared.harness.tools, &(Lemieux.Tool.name(&1) == "agent_memory")) == 1

    refute Enum.any?(
             prepared.harness.applied,
             &(&1["module"] == "Lemieux.Extensions.AgentMemory")
           )

    assert {:ok, session} = Runtime.start_session(options, opts)
    id = Session.id(session)
    Runtime.stop_sessions(opts[:supervisor])

    for command <- [:run, :tui] do
      assert {:ok, off} =
               Options.parse(flags ++ ["--resume", id, "--agent-memory", "off"], command: command)

      assert {:ok, resumed} = Runtime.prepare(off, opts)
      refute Enum.any?(resumed.harness.tools, &(Lemieux.Tool.name(&1) == "agent_memory"))

      assert {Lemieux.Extensions.Continuity.Strategy, %{policy: %{agent_memory: nil}}} =
               resumed.harness.compaction
    end
  end

  test "TUI starts with a session-only tool, and a later resume uses the current grant", ctx do
    opts = Keyword.put(ctx.runtime, :provider, Scripted.new([]))
    tasks = Lemieux.Supervisor.task_supervisor(opts[:supervisor])
    flags = ["--config", "none", "--no-sandbox", "--model", "test:model"]
    assert {:ok, options} = Options.parse(flags ++ ["--agent-memory", "session"], command: :tui)
    assert {:ok, session, _ready} = TUI.prepare_start(options, opts, self(), tasks)
    snapshot = Session.snapshot(session)
    assert "agent_memory" in snapshot.tools
    id = Session.id(session)
    Runtime.stop_sessions(opts[:supervisor])
    refute File.exists?(Path.join(ctx.state, "agent-memory"))

    assert {:ok, without} = Options.parse(flags ++ ["--resume", id], command: :run)
    assert {:ok, plain} = Runtime.start_session(without, opts)
    refute "agent_memory" in Session.snapshot(plain).tools
    Runtime.stop_sessions(opts[:supervisor])

    assert {:ok, project} =
             Options.parse(flags ++ ["--agent-memory", "project", "--resume", id], command: :run)

    assert {:error, changed} =
             Runtime.prepare(project, Keyword.put(opts, :cwd, Path.dirname(ctx.work)))

    assert changed =~ "outside the current project"
  end

  test "implicit session memory follows existing sessions without widening a disabled catalog",
       ctx do
    opts = Keyword.put(ctx.runtime, :provider, Scripted.new([]))
    flags = ~w(--config none --no-sandbox --model test:model)

    for {extra, enabled?} <- [{[], true}, {~w(--agent-memory off), false}] do
      assert {:ok, options} = Options.parse(flags ++ extra, command: :tui)
      assert {:ok, session} = Runtime.start_session(options, opts)
      assert "agent_memory" in Session.snapshot(session).tools == enabled?
      id = Session.id(session)
      Runtime.stop_sessions(opts[:supervisor])
      assert {:ok, resumed} = Options.parse(flags ++ ["--resume", id], command: :tui)
      assert {:ok, prepared} = Runtime.prepare(resumed, opts)

      assert Enum.any?(prepared.harness.tools, &(Lemieux.Tool.name(&1) == "agent_memory")) ==
               enabled?

      assert {:ok, explicit} =
               Options.parse(flags ++ ["--resume", id, "--agent-memory", "session"],
                 command: :tui
               )

      assert {:ok, prepared} = Runtime.prepare(explicit, opts)
      assert Enum.any?(prepared.harness.tools, &(Lemieux.Tool.name(&1) == "agent_memory"))
    end
  end

  test "a saved reduced catalog keeps its tool boundary when project memory becomes a default",
       ctx do
    assert {:ok, options} = Options.parse(["--config", "none", "--no-sandbox"], command: :run)
    opts = Keyword.put(ctx.runtime, :provider, Scripted.new([]))

    assert {:ok, original} =
             Runtime.start_session(options, Keyword.put(opts, :tools, [Lemieux.Tools.Read]))

    id = Session.id(original)
    Runtime.stop_sessions(opts[:supervisor])
    File.write!(ctx.config, JSON.encode!(%{"version" => 1, "agent_memory" => "project"}))
    argv = ["--config", ctx.config, "--resume", id, "--no-sandbox"]
    assert {:ok, resumed} = Options.parse(argv, command: :run)
    assert {:ok, prepared} = Runtime.prepare(resumed, opts)
    refute Enum.any?(prepared.harness.tools, &(Lemieux.Tool.name(&1) == "agent_memory"))
    assert {:ok, selected} = Options.parse(argv ++ ["--recall-key", "one"], command: :run)
    assert {:error, reason} = Runtime.prepare(selected, opts)
    assert reason =~ "replacement tool catalog"
  end

  test "project scope uses the canonical workspace and requires a local state directory", ctx do
    sub = Path.join(ctx.work, "sub")
    File.mkdir_p!(sub)
    assert AgentMemory.directory(ctx.state, sub) == AgentMemory.directory(ctx.state, ctx.work)
    refute AgentMemory.directory(ctx.state, sub) == AgentMemory.directory(ctx.state, ctx.tmp_dir)
    assert {:ok, options} = Options.parse(["--config", "none", "--agent-memory", "project"])
    opts = Keyword.merge(ctx.runtime, provider: Scripted.new([]), state_dir: nil)
    assert {:error, reason} = Runtime.prepare(options, opts)
    assert reason =~ "state directory"

    assert {:error, reason} =
             Runtime.prepare(
               options,
               Keyword.merge(opts, state_dir: ctx.state, environment: __MODULE__)
             )

    assert reason =~ "local workspace"
  end

  test "a configured sandbox hides the first project write with a shared state directory", ctx do
    alias Lemieux.Environment.{Local, Sandbox}
    # Construct a host sandbox without probing the machine's command backend.
    env =
      {Sandbox,
       %Sandbox{backend: :bubblewrap, executable: "bwrap", shell: "sh", inner: Local.new()}}

    flags = ["--agent-memory", "project", "--config", "none"]
    assert {:ok, options} = Options.parse(flags, command: :run)
    opts = Keyword.merge(ctx.runtime, provider: Scripted.new([]), environment: env)
    assert {:ok, prepared} = Runtime.prepare(options, opts)
    path = AgentMemory.directory(ctx.state, ctx.work)
    assert Sandbox.protected?(prepared.harness.environment, ctx.work, path)
    refute File.exists?(Path.dirname(path))

    assert {:error, "project agent memory requires a local workspace"} =
             Runtime.start(prepared, environment: __MODULE__)

    assert {:ok, _session} = Runtime.start(prepared)
    assert File.dir?(Path.dirname(path))
    refute File.exists?(path)
  end

  defp run(ctx, flags, provider, prompt) do
    opts = Keyword.put(ctx.runtime, :provider, provider)

    argv =
      ["run", "--config", ctx.config, "--model", "test:model", "--no-sandbox" | flags] ++ [prompt]

    capture_io(fn ->
      capture_io(:stderr, fn -> assert CLI.run(argv, opts) == :ok end)
    end)
  end

  test "a last-minute workspace change cannot rebind a prepared memory grant", ctx do
    {:ok, options} =
      Options.parse(~w(--config none --agent-memory project --no-sandbox), command: :run)

    {:ok, prepared} =
      Runtime.prepare(options, Keyword.put(ctx.runtime, :provider, Scripted.new([])))

    assert {:error, message} = Runtime.start(prepared, cwd: ctx.tmp_dir)
    assert message =~ "workspace"
  end

  test "piped context is ineligible but command line instructions are still recordable", ctx do
    quote = "Use quartz for exports."

    for {parts, stdin, allowed} <- [
          {["Inspect", "-"], quote, false},
          {[quote, "-"], "background", true}
        ] do
      args = %{
        "action" => "record",
        "lifetime" => "project",
        "key" => "export.format",
        "excerpt" => quote
      }

      provider =
        Scripted.new([Scripted.tool_call("r", "agent_memory", args), Scripted.complete("done")])

      report = json_run(ctx, provider, parts, stdin: stdin)
      assert report["memory"]["recorded"] == if(allowed, do: ["export.format"], else: [])
      target = {:project, AgentMemory.directory(ctx.state, ctx.work)}
      assert match?({:ok, _}, Storage.recall(target, "export.format")) == allowed
    end
  end

  test "required recall refuses a missing key before inference, best effort reports the miss",
       ctx do
    provider = Scripted.new([Scripted.complete("done")])

    assert %{"exit_status" => 0, "memory" => %{"outcome" => "not_found"}} =
             json_run(ctx, provider, ~w(--recall-key missing export))

    assert %{"exit_status" => status, "memory" => %{"outcome" => "not_found"}} =
             json_run(ctx, provider, ~w(--require-recall-key missing export))

    assert status != 0
    assert length(Scripted.requests(provider)) == 1
  end

  defp json_run(ctx, provider, args, overrides \\ []) do
    opts = Keyword.merge(ctx.runtime, [provider: provider] ++ overrides)

    argv = [
      "run",
      "--config",
      ctx.config,
      "--model",
      "test:model",
      "--no-sandbox",
      "--output-format",
      "json",
      "--agent-memory",
      "project" | args
    ]

    {json, _stderr} = with_io(:stderr, fn -> capture_io(fn -> CLI.run(argv, opts) end) end)
    JSON.decode!(json)
  end

  test "a read-only grant survives picking a session, and required keys use the explicit byte budget",
       ctx do
    target = {:project, AgentMemory.directory(ctx.state, ctx.work)}
    keys = Enum.map(1..8, &"key#{&1}")
    for key <- keys, do: assert({:ok, _} = Storage.set(target, key, String.duplicate(key, 100)))
    flags = ~w(--memory-access read-only) ++ Enum.flat_map(keys, &["--require-recall-key", &1])
    provider = Scripted.new([Scripted.complete("done")])
    report = json_run(ctx, provider, flags ++ ["export"])
    assert report["memory"]["recalled"] == keys
    assert report["memory"]["added_bytes"] > 2048
    assert [%{"delivered" => true}] = report["memory"]["receipts"]
    report = json_run(ctx, provider, flags ++ ~w(--memory-max-bytes 512 export))
    assert report["memory"]["outcome"] == "over_budget"
    assert [request] = Scripted.requests(provider)
    refute request.system =~ "action=record"
    tool = Enum.find(request.tools, &is_struct(&1, Lemieux.Extensions.AgentMemory.Tool))
    assert tool.access == :read_only
    assert {:error, _} = tool.__struct__.run(tool, %{"action" => "forget"}, %{})
    {:ok, opts} = Options.parse(~w(--config none --agent-memory project) ++ flags, command: :tui)
    resumed = Runtime.resume_options(opts, "session")
    assert Keyword.get_values(resumed.given, :require_recall_key) == keys
    assert resumed.given[:memory_access] == "read-only"
  end
end
