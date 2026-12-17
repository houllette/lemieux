defmodule Lemieux.CLI.FileScopeTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.{Config, Options, Runtime}
  alias Lemieux.Environment
  alias Lemieux.Extensions.Permissions
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias Lemieux.Tools.{Glob, Grep, Read, Write}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "projects")
    cwd = Path.join(root, "app")
    other = Path.join(root, "lib")
    for repo <- [cwd, other], do: File.mkdir_p!(Path.join(repo, ".git"))
    File.write!(Path.join(other, "sample.txt"), "sibling needle")
    File.write!(Path.join(cwd, "sample.txt"), "local")
    File.write!(Path.join(dir, "private"), "outside")
    runtime = :"file_scope_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    opts = [supervisor: runtime, cwd: cwd, store: JSONL.new(Path.join(dir, "sessions"))]
    %{cwd: cwd, root: root, other: other, opts: opts}
  end

  defp prepare(ctx, provider, args) do
    {:ok, options} = Options.parse(["--config", "none", "--no-delegate" | args])
    config = %Config{settings: %{"permissions" => %{"deny" => ["Read(../lib/denied)"]}}}

    {:ok, prepared} =
      Runtime.prepare(%{options | config: config}, Keyword.put(ctx.opts, :provider, provider))

    prepared
  end

  test "scripted tools share the parent boundary and see a mode change on the next request",
       ctx do
    File.write!(Path.join(ctx.other, "denied"), "hidden")
    File.ln_s!("../lib/denied", Path.join(ctx.cwd, "alias"))
    File.mkdir!(Path.join(ctx.other, "nested"))
    File.ln_s!("../lib/nested", Path.join(ctx.cwd, "shortcut"))

    provider =
      Scripted.new([
        Scripted.tool_call("local", "read", %{"path" => "sample.txt"}),
        Scripted.tool_call("read", "read", %{"path" => "../lib/sample.txt"}),
        Scripted.tool_call("search", "grep", %{"path" => "../lib", "pattern" => "needle"}),
        Scripted.tool_call("find", "glob", %{"path" => ctx.other, "pattern" => "*.txt"}),
        Scripted.tool_call("edit", "edit", %{
          "path" => "../lib/sample.txt",
          "old" => "needle",
          "new" => "result"
        }),
        Scripted.tool_call("write", "write", %{"path" => "../lib/new.txt", "content" => "saved"}),
        Scripted.tool_call("deny", "read", %{"path" => "alias"}),
        Scripted.tool_call("nested", "read", %{"path" => "shortcut/../denied"}),
        Scripted.tool_call("outside", "read", %{"path" => "../../private"}),
        Scripted.complete("done"),
        Scripted.tool_call("narrow", "read", %{"path" => "../lib/sample.txt"}),
        Scripted.complete("done")
      ])

    prepared =
      prepare(ctx, provider, ["--permission-mode", "full_auto", "--system", "Compare files."])

    {:ok, session} = Runtime.start(prepared)
    assert {:ok, %{entries: entries}} = Lemieux.Testing.prompt(session, "Compare both projects")
    results = for %{type: :tool_result, payload: payload} <- entries, do: payload
    assert [local, read, grep, glob, _, _, denied, nested, outside] = results
    assert local["output"] =~ "local"
    assert read["output"] =~ "sibling needle"
    assert grep["output"] =~ "../lib/sample.txt"
    assert glob["output"] =~ "../lib/sample.txt"
    assert File.read!(Path.join(ctx.other, "sample.txt")) == "sibling result"
    assert File.read!(Path.join(ctx.other, "new.txt")) == "saved"
    assert denied["outcome"] == "denied"
    assert nested["outcome"] == "denied"
    assert outside["output"] =~ "outside"

    first = hd(Scripted.requests(provider))
    assert first.system == "Compare files."
    assert read_description(first) =~ "File and search root is #{JSON.encode!(ctx.root)}"

    :ok = Permissions.set_mode(prepared.permissions, :auto)
    assert {:ok, %{entries: entries}} = Lemieux.Testing.prompt(session, "Read again")
    narrow = entries |> Enum.filter(&(&1.type == :tool_result)) |> List.last()
    assert narrow.payload["output"] =~ "outside"

    last = List.last(Scripted.requests(provider))
    assert last.system == "Compare files."
    assert read_description(last) == Read.description()

    Runtime.stop_sessions(ctx.opts[:supervisor])
  end

  defp read_description(request) do
    request.tools |> Enum.find(&(Lemieux.Tool.name(&1) == "read")) |> Lemieux.Tool.description()
  end

  test "a live switch from auto widens only the original local workspace", ctx do
    prepared = prepare(ctx, Scripted.new([]), [])
    env = prepared.harness.environment
    read = fn -> Environment.read_file(env, ctx.cwd, "../lib/sample.txt") end
    assert {:error, :outside_worktree} = read.()
    :ok = Permissions.set_mode(prepared.permissions, :full_auto)
    assert {:ok, "sibling needle"} = read.()
    assert {:error, :outside_worktree} = Environment.read_file(env, ctx.root, "../private")
    :ok = Permissions.set_mode(prepared.permissions, :ask)
    assert {:error, :outside_worktree} = read.()
  end

  test "a sibling link cannot escape through file or search tools", ctx do
    File.ln_s!("../..", Path.join(ctx.other, "escape"))
    prepared = prepare(ctx, Scripted.new([]), ["--permission-mode", "full_auto"])
    context = %{cwd: ctx.cwd, environment: prepared.harness.environment}

    for {tool, args} <- [
          {Read, %{}},
          {Write, %{"content" => "bad"}},
          {Grep, %{"pattern" => "outside"}},
          {Glob, %{"pattern" => "*"}}
        ],
        path <- ["../lib/escape/private", "../../private", Path.join(ctx.tmp_dir, "private")] do
      assert {:error, message} = tool.run(Map.put(args, "path", path), context)
      assert message =~ "outside"
    end

    assert File.read!(Path.join(ctx.tmp_dir, "private")) == "outside"
  end
end
