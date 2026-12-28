defmodule Lemieux.Extensions.Workspace.RulesTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.Compatibility
  alias Lemieux.Extensions.Workspace
  alias Lemieux.Extensions.Workspace.Discovery
  alias Lemieux.Extensions.Workspace.Rules
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Tools.Write
  alias LemieuxTest.Paths

  @moduletag :tmp_dir

  defmodule ExternalTool do
    @moduledoc false
    @behaviour Lemieux.Tool

    @impl Lemieux.Tool
    def name, do: "external_tool"
    @impl Lemieux.Tool
    def description, do: "Non-native fixture tool with a path argument."
    @impl Lemieux.Tool
    def schema, do: %{"type" => "object", "properties" => %{"path" => %{"type" => "string"}}}
    @impl Lemieux.Tool
    def run(%{"path" => path}, _context), do: {:ok, "ran #{path}"}
  end

  defp rule(dir, name, text), do: Paths.write(dir, ".claude/rules/#{name}", text)

  defp discover(dir) do
    File.mkdir_p!(Path.join(dir, ".git"))
    assert {:ok, workspace} = Discovery.discover(dir, personal?: false, bundled_skills?: false)
    workspace
  end

  defp session(dir, workspace, provider) do
    harness = Workspace.apply(Harness.new(tools: [Write]), workspace)
    launch(dir, harness, provider)
  end

  defp launch(dir, harness, provider, extra \\ []) do
    runtime = LemieuxTest.SessionFixtures.new_runtime()

    opts =
      [
        supervisor: runtime,
        provider: provider,
        store: JSONL.new(Path.join(dir, "sessions")),
        model: "test:model",
        cwd: dir,
        harness: harness
      ] ++ extra

    assert {:ok, session} = Lemieux.start_session(opts)
    {session, opts}
  end

  test "scoped guidance is visible before a first write can land", %{tmp_dir: dir} do
    rule(
      dir,
      "api.md",
      "---\npaths:\n  - src/**/*.{ts,tsx}\n---\nRULE-CANARY: validate API input"
    )

    workspace = discover(dir)
    File.mkdir_p!(Path.join(dir, "src"))
    call = Scripted.tool_call("write", "write", %{"path" => "src/api.ts", "content" => "safe"})

    provider =
      Scripted.new([
        call,
        fn request ->
          refute File.exists?(Path.join(dir, "src/api.ts"))
          assert request.system =~ "RULE-CANARY"
          call
        end,
        Scripted.complete("done")
      ])

    {session, _opts} = session(dir, workspace, provider)
    assert {:ok, result} = Lemieux.Testing.prompt(session, "work")
    assert File.read!(Path.join(dir, "src/api.ts")) == "safe"

    assert Enum.any?(
             result.entries,
             &(&1.type == :tool_result and &1.payload["outcome"] == "denied")
           )

    refute hd(Scripted.requests(provider)).system =~ "RULE-CANARY"

    assert {:ok, %{value: %{"active" => [_digest]}}} =
             Session.document(session, "lemieux.workspace_rules")
  end

  test "root-anchored globs do not activate on unrelated nested files", %{tmp_dir: dir} do
    rule(dir, "markdown.md", "---\npaths: '*.md'\n---\nROOT-MARKDOWN-CANARY")
    File.mkdir_p!(Path.join(dir, "nested"))

    provider =
      Scripted.new([
        Scripted.tool_call("write", "write", %{"path" => "nested/doc.md", "content" => "nested"}),
        Scripted.complete("done")
      ])

    {session, _opts} = session(dir, discover(dir), provider)
    assert {:ok, _result} = Lemieux.Testing.prompt(session, "work")
    assert File.read!(Path.join(dir, "nested/doc.md")) == "nested"

    refute Enum.any?(
             Scripted.requests(provider),
             &String.contains?(&1.system, "ROOT-MARKDOWN-CANARY")
           )

    assert {:ok, %{value: nil}} = Session.document(session, "lemieux.workspace_rules")
  end

  test "global rules load while malformed scopes and external symlinks are diagnosed", %{
    tmp_dir: dir
  } do
    rule(dir, "global.md", "GLOBAL-CANARY")
    rule(dir, "malformed.md", "---\npaths: 123\n---\nMALFORMED-CANARY")
    outside = Path.join(System.tmp_dir!(), "rule-secret-#{System.unique_integer([:positive])}")
    File.write!(outside, "OUTSIDE-SECRET-CANARY")
    on_exit(fn -> File.rm(outside) end)
    link = rule(dir, "outside.md", "placeholder")
    File.rm!(link)
    File.ln_s!(outside, link)
    workspace = discover(dir)
    prompt = Discovery.system_prompt(workspace, "base")
    assert prompt =~ "GLOBAL-CANARY"
    refute prompt =~ "MALFORMED-CANARY"
    refute prompt =~ "OUTSIDE-SECRET-CANARY"
    assert length(workspace.diagnostics) == 2
    assert Enum.all?(workspace.diagnostics, &String.contains?(&1, "rule skipped"))
    report = Compatibility.report(workspace) |> JSON.encode!()
    refute report =~ "GLOBAL-CANARY"
    refute report =~ "OUTSIDE-SECRET-CANARY"
  end

  test "resume uses a changed rule body and activates its new digest", %{tmp_dir: dir} do
    path = rule(dir, "api.md", "---\npaths: src/**\n---\nOLD-RULE-CANARY")
    File.mkdir_p!(Path.join(dir, "src"))

    provider =
      Scripted.new([
        Scripted.tool_call("write", "write", %{"path" => "src/old", "content" => "x"}),
        Scripted.complete("loaded")
      ])

    workspace = discover(dir)
    [%{digest: original}] = workspace.rule_files
    {session, opts} = session(dir, workspace, provider)
    assert {:ok, %{stop_reason: :stop}} = Lemieux.Testing.prompt(session, "load")
    assert active_rules(session) == [original]
    id = LemieuxTest.SessionFixtures.stop(%{runtime: opts[:supervisor]}, session)
    File.write!(path, "---\npaths: src/**\n---\nNEW-RULE-CANARY")
    call = Scripted.tool_call("write", "write", %{"path" => "src/new", "content" => "x"})

    provider = Scripted.new([call, Scripted.complete("updated")])
    workspace = discover(dir)
    [%{digest: updated}] = workspace.rule_files
    refute updated == original
    harness = Workspace.apply(Harness.new(tools: [Write]), workspace)

    assert {:ok, resumed} =
             Lemieux.resume_session(
               Keyword.merge(opts, resume: id, harness: harness, provider: provider)
             )

    assert active_rules(resumed) == [original]
    assert {:ok, %{stop_reason: :stop}} = Lemieux.Testing.prompt(resumed, "continue")
    assert active_rules(resumed) == [original, updated]
    refute File.exists?(Path.join(dir, "src/new"))
    assert [_, request] = Scripted.requests(provider)
    assert request.system =~ "NEW-RULE-CANARY"
    refute request.system =~ "OLD-RULE-CANARY"
  end

  defp active_rules(session) do
    assert {:ok, %{value: %{"active" => active}}} =
             Session.document(session, "lemieux.workspace_rules")

    active
  end

  test "subdirectory globstar rules do not match files in sibling directories", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, ".git"))
    sub = Paths.directory!(dir, "sub")
    sibling = Paths.directory!(dir, "sibling")
    rule(sub, "sub.md", "---\npaths:\n  - '**/*.ts'\n---\nSUB-RULE-CANARY")
    assert {:ok, workspace} = Discovery.discover(sub, personal?: false, bundled_skills?: false)

    provider =
      Scripted.new([
        Scripted.tool_call("w1", "write", %{"path" => "sibling/app.ts", "content" => "sibling"}),
        Scripted.tool_call("w2", "write", %{"path" => "sub/app.ts", "content" => "sub"}),
        Scripted.complete("done")
      ])

    {session, _opts} = session(dir, workspace, provider)
    assert {:ok, _result} = Lemieux.Testing.prompt(session, "work")
    assert File.read!(Path.join(sibling, "app.ts")) == "sibling"
    refute File.exists?(Path.join(sub, "app.ts"))

    assert [first, second, third] = Scripted.requests(provider)
    refute first.system =~ "SUB-RULE-CANARY"
    refute second.system =~ "SUB-RULE-CANARY"
    assert third.system =~ "SUB-RULE-CANARY"
  end

  test "non-native tools ignore arguments[\"path\"] and do not activate scoped rules", %{
    tmp_dir: dir
  } do
    rule(dir, "api.md", "---\npaths:\n  - src/**/*.ts\n---\nNATIVE-ONLY-CANARY")
    workspace = discover(dir)
    harness = Workspace.apply(Harness.new(tools: [ExternalTool]), workspace)

    provider =
      Scripted.new([
        Scripted.tool_call("ext", "external_tool", %{"path" => "src/api.ts"}),
        Scripted.complete("done")
      ])

    {session, _} = launch(dir, harness, provider)

    assert {:ok, result} = Lemieux.Testing.prompt(session, "work")

    assert Enum.any?(
             result.entries,
             &(&1.type == :tool_result and &1.payload["output"] == "ran src/api.ts")
           )

    refute Enum.any?(
             Scripted.requests(provider),
             &String.contains?(&1.system, "NATIVE-ONLY-CANARY")
           )

    assert {:ok, %{value: nil}} = Session.document(session, "lemieux.workspace_rules")
  end

  test "prepare_next_turn leaves request.system unchanged when no scoped rules are active", %{
    tmp_dir: dir
  } do
    rule(dir, "api.md", "---\npaths:\n  - src/**/*.ts\n---\nSCOPED-CANARY")
    workspace = discover(dir)
    harness = Rules.attach(Harness.new(tools: [Write]), workspace.rule_files)
    provider = Scripted.new([Scripted.complete("done")])

    {session, _} = launch(dir, harness, provider, system: "BASE-SYSTEM")

    assert {:ok, _result} = Lemieux.Testing.prompt(session, "hello")
    assert [request] = Scripted.requests(provider)
    assert request.system == "BASE-SYSTEM"
  end
end
