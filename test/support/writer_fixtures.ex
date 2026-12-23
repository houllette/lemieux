defmodule LemieuxTest.WriterFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias Lemieux.Writers
  alias Lemieux.Writers.Plan
  alias Lemieux.Writers.Worktree

  @spec workspace(context :: map()) :: map()
  def workspace(%{tmp_dir: dir}) do
    root = Path.join(dir, "repo")
    File.mkdir_p!(root)
    git(root, ["init", "--quiet"])
    File.write!(Path.join(root, "original.txt"), "original\n")
    git(root, ["add", "original.txt"])

    git(root, [
      "-c",
      "user.name=Fixture",
      "-c",
      "user.email=fixture@example.invalid",
      "commit",
      "--quiet",
      "-m",
      "fixture"
    ])

    runtime = :"writers_test_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    store = JSONL.new(Path.join(dir, "sessions"))

    {:ok, parent} =
      Lemieux.start_session(
        supervisor: runtime,
        store: store,
        provider: Scripted.new([Scripted.complete("parent")]),
        model: "test:model",
        tools: [],
        cwd: root,
        job_limits: [max_requests: 20]
      )

    workspace = Worktree.new(root: root, directory: Path.join(dir, "writers"))
    %{root: root, parent: parent, workspace: workspace, runtime: runtime, store: store}
  end

  @spec ready(ctx :: map(), extra :: keyword()) :: {Writers.Ref.t(), map()}
  def ready(ctx, extra \\ []) do
    {group, result} = writer_result(ctx, extra)
    assert result.status == :ready
    {group, result}
  end

  @spec writer_result(ctx :: map(), extra :: keyword()) :: {Writers.Ref.t(), map()}
  def writer_result(ctx, extra) do
    File.write!(Path.join(ctx.root, "unrelated.txt"), "keep my work\n")
    plan = Plan.new(id: "one", task: "Create one.txt", paths: ["one.txt"], tools: ["write"])

    factory = fn _, _ ->
      provider =
        Scripted.new([
          Scripted.tool_call("write", "write", %{"path" => "one.txt", "content" => "one\n"}),
          Scripted.complete(Keyword.get(extra, :report, report("one")))
        ])

      {:ok,
       [provider: provider, model: "test:model", tools: [Lemieux.Tools.Write], compact_at: nil]}
    end

    {:ok, group} =
      Writers.start(
        ctx.parent,
        [plan],
        Keyword.merge(options(factory, ctx), Keyword.delete(extra, :report))
      )

    assert {:ok, result} = Writers.await(group)
    {group, result}
  end

  @spec digests(result :: map()) :: [String.t()]
  def digests(result), do: Enum.map(result.writers, & &1.artifact.digest)

  @spec options(factory :: function(), ctx :: map()) :: keyword()
  def options(factory, ctx) do
    [
      workspace: ctx.workspace,
      factory: factory,
      authorize: fn _action, _context, principal ->
        if principal == :owner, do: :ok, else: {:error, :unauthorized}
      end,
      authority: :owner,
      verify: fn workspace, plan, _result ->
        assert File.read!(Path.join(workspace.cwd, "#{plan.id}.txt")) == "#{plan.id}\n"
        {:ok, %{"status" => "passed", "check" => "fixture contents"}}
      end,
      checks: fn cwd ->
        assert File.read!(Path.join(cwd, "unrelated.txt")) == "keep my work\n"
        {:ok, %{"status" => "passed", "check" => "integration fixture"}}
      end
    ]
  end

  @spec report(summary :: String.t()) :: String.t()
  def report(summary),
    do: JSON.encode!(%{"summary" => summary, "critical_findings" => [], "uncertainties" => []})

  @spec git(cwd :: Path.t(), args :: [String.t()]) :: {binary(), 0}
  def git(cwd, args) do
    assert {_output, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
  end
end
