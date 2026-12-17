defmodule Lemieux.CLI.Learning.ContainerPathsTest do
  use ExUnit.Case, async: true
  alias Lemieux.Checkpoint
  alias Lemieux.CLI.Learning.Container
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Extensions.Permissions
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias Lemieux.Tool
  alias Lemieux.Tool.Descriptor
  alias Lemieux.Tools.Bash
  alias Lemieux.Tools.Read
  alias Lemieux.Tools.Write

  @moduletag :tmp_dir

  test "the CLI advertises the container's working directory without leaking a host snapshot", %{
    tmp_dir: dir
  } do
    {:ok, options} = Options.parse(~w(--config none --model test:local --no-delegate))
    host = [cwd: dir, state_dir: dir, store: JSONL.new(dir), provider: Scripted.new([])]

    for workdir <- ["/workspace", "/app"] do
      environment =
        {Container,
         %{image: "sha256:" <> String.duplicate("a", 64), user: "1000:1000", workdir: workdir}}

      {:ok, prepared} = Runtime.prepare(options, Keyword.put(host, :environment, environment))
      system = prepared.harness.system
      assert system =~ "- Working directory: #{workdir}\n"
      assert system =~ "- Date: "
      refute system =~ dir
      refute system =~ "- Git:"
      refute system =~ "- Platform:"
      refute system =~ "- Shell:"
    end

    {:ok, local} = Runtime.prepare(options, host)
    assert local.harness.system =~ "- Working directory: #{Path.expand(dir)}"
    assert local.harness.system =~ "- Platform:"
  end

  test "auto mode recognizes the container boundary while current deny rules still win", %{
    tmp_dir: cwd
  } do
    environment =
      {Container,
       %{image: "sha256:" <> String.duplicate("a", 64), user: "1000:1000", workdir: "/workspace"}}

    assert Sandbox.sandboxed?(environment)
    {:ok, policy} = Permissions.init(mode: :auto, non_interactive: :deny)
    call = %{id: "verify", name: "bash", arguments: %{"command" => "make test"}}

    context = %{
      cwd: cwd,
      environment: environment,
      tool_descriptor: Bash |> Tool.descriptor() |> Descriptor.to_map()
    }

    assert :allow = Permissions.check(policy, call, context)

    {:ok, restricted} =
      Permissions.init(mode: :auto, non_interactive: :deny, deny: ["Bash(make test)"])

    assert {:deny, reason} = Permissions.check(restricted, call, context)
    assert reason =~ "denied by the permission rule"
  end

  test "logical container paths and file tools share one confined workspace", %{tmp_dir: cwd} do
    state = %{workdir: "/app"}
    assert {:ok, :created} = Container.write_file(state, cwd, "/app/result.txt", "inside")
    assert {:ok, "inside"} = Container.read_file(state, cwd, "result.txt")
    assert {:ok, "inside"} = Container.read_file(state, cwd, "/app/result.txt")
    assert {:error, :outside_worktree} = Container.read_file(state, cwd, "/app/../../outside.txt")
    assert {:error, :outside_worktree} = Container.read_file(state, cwd, "/Users/other/secret")
  end

  test "changing path spelling preserves the read requirement and detects stale content", %{
    tmp_dir: cwd
  } do
    runtime = __MODULE__.Runtime
    start_supervised!({Lemieux.Supervisor, name: runtime})

    context = %{
      cwd: cwd,
      session: self(),
      session_id: "container-file-state",
      supervisor: runtime,
      environment: {Container, %{workdir: "/workspace"}}
    }

    file = Path.join(cwd, "value.txt")
    File.write!(file, "original")
    relative = %{"path" => "value.txt", "content" => "updated"}
    absolute = %{"path" => "/workspace/value.txt", "content" => "again"}

    assert {:error, %{metadata: %{"mutation" => %{"precondition" => "read_required"}}}} =
             Write.run(relative, context)

    assert {:ok, _} = Read.run(%{"path" => absolute["path"]}, context)
    assert {:ok, _} = Write.run(relative, context)
    assert File.read!(file) == "updated"
    assert {:ok, _} = Write.run(absolute, context)
    assert File.read!(file) == "again"

    File.write!(file, "outside edit")

    assert {:error, %{metadata: %{"mutation" => %{"precondition" => "read_stale"}}}} =
             Write.run(relative, context)

    assert File.read!(file) == "outside edit"
  end

  test "checkpoints observe and undo edits made with absolute container paths", %{tmp_dir: dir} do
    cwd = Path.join(dir, "work")
    store = Path.join(dir, "checkpoints")
    File.mkdir!(cwd)

    for workdir <- ["/workspace", "/app"] do
      state = %{workdir: workdir}
      session = Path.basename(workdir)
      env = {Container, state}
      context = %{session_id: session, cwd: cwd, call_id: "edit", environment: env}
      target = Path.join(workdir, "value.txt")
      File.write!(Path.join(cwd, "value.txt"), "original")

      assert :ok = Checkpoint.capture(store, context, target, tool: "edit")
      assert {:ok, :overwritten} = Container.write_file(state, cwd, target, "changed")
      assert :ok = Checkpoint.record_after(store, context, target)

      assert {:ok, %{"edit" => %{"status" => "changed", "paths" => ["value.txt"]}}} =
               Checkpoint.effects(store, session, ["edit"])

      assert {:ok, %{restored: ["value.txt"], conflicts: []}} =
               Checkpoint.undo(store, session, environment: env)

      assert {:ok, "original"} = Container.read_file(state, cwd, target)

      for outside <- [workdir <> "/../other", workdir <> "-other/file", "/another/file"] do
        assert {:error, :outside_worktree} = Checkpoint.capture(store, context, outside)
        assert {:error, :outside_worktree} = Checkpoint.record_after(store, context, outside)
      end
    end
  end
end
