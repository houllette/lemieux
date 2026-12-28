defmodule Lemieux.WritersTest do
  use ExUnit.Case, async: true
  import LemieuxTest.GitFixture, only: [git: 2]
  import LemieuxTest.WriterFixtures

  alias Lemieux.Checkpoint.Git
  alias Lemieux.CLI.Tasks
  alias Lemieux.Clock.Manual
  alias Lemieux.Jobs.Journal
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Writers
  alias Lemieux.Writers.Artifact
  alias Lemieux.Writers.Custody
  alias Lemieux.Writers.Plan
  alias Lemieux.Writers.Worktree
  alias LemieuxTest.Analysis
  alias LemieuxTest.Paths
  alias LemieuxTest.Sync

  @moduletag :tmp_dir

  setup_all do
    LemieuxTest.GitFixture.seed(%{"original.txt" => "original\n"})
  end

  setup {LemieuxTest.WriterFixtures, :workspace}

  test "writers keep their lease open until background analysis and the final patch finish",
       ctx do
    observer = self()

    provider =
      Scripted.new([
        Scripted.tool_call("analyze", "analyze", %{}),
        Scripted.complete(report("Waiting for analysis")),
        Scripted.tool_call("write", "write", %{"path" => "one.txt", "content" => "one\n"}),
        Scripted.complete(report("Analysis completed; created one.txt"))
      ])

    plan =
      Plan.new(
        id: "one",
        task: "Analyze then write",
        paths: ["one.txt"],
        tools: ["analyze", "write"]
      )

    factory = fn _, _ ->
      {:ok,
       [
         provider: provider,
         model: "test:model",
         tools: [%Analysis{owner: observer}, Lemieux.Tools.Write]
       ]}
    end

    {:ok, group} = Writers.start(ctx.parent, [plan], options(factory, ctx))
    assert_receive {:analysis, worker, writer_id}
    # Read the live coordinator and its native command before releasing the gate.
    assert {:ok, %{writers: [%{status: :running}]}} = Writers.snapshot(group)

    assert {:ok, %{rows: [%{kind: :agent, agent_type: :writer} = agent, %{kind: :command} = row]}} =
             Tasks.snapshot(ctx.parent)

    assert row.parent_id == agent.id
    assert row.owner_id == writer_id
    assert row.managed? and row.running?
    send(worker, :finish)

    assert {:ok, %{status: :ready, writers: [%{status: :completed} = writer]}} =
             Writers.await(group)

    assert File.read!(writer.artifact.report_path) =~ "Analysis completed"
    assert {:ok, %{detail: detail}} = Tasks.snapshot(ctx.parent, agent.id)
    assert detail.logs == "Analysis completed; created one.txt"
    File.write!(writer.artifact.report_path, "changed after export")
    assert {:ok, %{detail: changed}} = Tasks.snapshot(ctx.parent, agent.id)
    assert changed.logs =~ "digest no longer matches"
    assert length(Scripted.requests(provider)) == 4
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert :ok = Writers.close(group, :owner)
  end

  test "independent writers return isolated patches and integrate only after review", ctx do
    File.write!(Path.join(ctx.root, "unrelated.txt"), "keep my work\n")

    plans =
      for id <- ["alpha", "beta"],
          do: Plan.new(id: id, task: "Create #{id}.txt", paths: ["#{id}.txt"], tools: ["write"])

    observer = self()

    factory = fn plan, _workspace ->
      send(observer, {:prepared, plan.id})

      provider =
        Scripted.new([
          Scripted.tool_call("write-#{plan.id}", "write", %{
            "path" => "#{plan.id}.txt",
            "content" => "#{plan.id}\n"
          }),
          Scripted.complete(report(plan.id))
        ])

      {:ok,
       [provider: provider, model: "test:model", tools: [Lemieux.Tools.Write], compact_at: nil]}
    end

    {:ok, group} = Writers.start(ctx.parent, plans, options(factory, ctx))
    assert_receive {:prepared, "alpha"}
    assert_receive {:prepared, "beta"}
    assert {:ok, result} = Writers.await(group)
    assert result.status == :ready
    assert Enum.map(result.writers, & &1.id) == ["alpha", "beta"]
    assert Enum.all?(result.writers, &(&1.status == :completed))
    refute File.exists?(Path.join(ctx.root, "alpha.txt"))
    artifacts = Enum.map(result.writers, & &1.artifact.digest)
    assert {:error, :unauthorized} = Writers.integrate(group, artifacts, :stranger)
    assert {:ok, integrated} = Writers.integrate(group, artifacts, :owner)
    assert integrated.status == :integrated
    assert :ok = Writers.cancel(group, :owner)
    assert {:ok, %{status: :integrated}} = Writers.snapshot(group)

    assert {:ok, %{value: %{"status" => "integrated"}}} =
             Session.document(ctx.parent, "lemieux.writers." <> group.id)

    assert File.read!(Path.join(ctx.root, "alpha.txt")) == "alpha\n"
    assert File.read!(Path.join(ctx.root, "beta.txt")) == "beta\n"
    assert File.read!(Path.join(ctx.root, "unrelated.txt")) == "keep my work\n"
    assert %{requests: 4} = result.budget
    assert Enum.all?(result.writers, &(&1.transcript_id != Session.info(ctx.parent).id))
    assert :ok = Writers.close(group, :owner)
  end

  test "overlapping scopes are refused before allocation", ctx do
    plans = [
      Plan.new(id: "one", task: "one", paths: ["src/"], tools: ["write"]),
      Plan.new(id: "two", task: "two", paths: ["src/file.ex"], tools: ["write"])
    ]

    assert {:error, {:overlapping_scopes, "one", "two"}} =
             Writers.start(
               ctx.parent,
               plans,
               options(fn _, _ -> flunk("factory must not run") end, ctx)
             )

    refute File.exists?(Path.join(elem(ctx.workspace, 1).directory, "worktrees"))
  end

  test "a missing read does not discard subsequently verified file effects", ctx do
    File.write!(Path.join(ctx.root, "unrelated.txt"), "keep my work\n")

    plan =
      Plan.new(id: "one", task: "Create one.txt", paths: ["one.txt"], tools: ["read", "write"])

    factory = fn _, _ ->
      provider =
        Scripted.new([
          Scripted.tool_call("probe", "read", %{"path" => "one.txt"}),
          Scripted.tool_call("write", "write", %{"path" => "one.txt", "content" => "one\n"}),
          Scripted.complete(report("one"))
        ])

      {:ok,
       [provider: provider, model: "test:model", tools: [Lemieux.Tools.Read, Lemieux.Tools.Write]]}
    end

    assert {:ok, group} = Writers.start(ctx.parent, [plan], options(factory, ctx))
    assert {:ok, %{status: :ready} = result} = Writers.await(group)
    assert hd(result.writers).artifact.verification["status"] == "passed"
    assert {:ok, _} = Writers.integrate(group, digests(result), :owner)
    assert File.read!(Path.join(ctx.root, "one.txt")) == "one\n"
    assert File.read!(Path.join(ctx.root, "unrelated.txt")) == "keep my work\n"
    assert :ok = Writers.close(group, :owner)
  end

  test "a failed mutating tool remains an effect failure after a later write", ctx do
    plan =
      Plan.new(id: "one", task: "Create one.txt", paths: ["one.txt"], tools: ["edit", "write"])

    factory = fn _, _ ->
      provider =
        Scripted.new([
          Scripted.tool_call("edit", "edit", %{
            "path" => "one.txt",
            "old" => "missing",
            "new" => "one"
          }),
          Scripted.tool_call("write", "write", %{"path" => "one.txt", "content" => "one\n"}),
          Scripted.complete(report("one"))
        ])

      {:ok,
       [provider: provider, model: "test:model", tools: [Lemieux.Tools.Edit, Lemieux.Tools.Write]]}
    end

    assert {:ok, group} = Writers.start(ctx.parent, [plan], options(factory, ctx))
    assert {:ok, %{status: :failed, writers: [writer]}} = Writers.await(group)
    assert writer.error == :failed_effect
    assert {:error, :not_ready} = Writers.integrate(group, [writer.artifact.digest], :owner)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert :ok = Writers.close(group, :owner)
  end

  defp noop_provider do
    Scripted.new([
      Scripted.tool_call("write", "write", %{"path" => "one.txt", "content" => "one\n"}),
      Scripted.tool_call("noop", "edit", %{
        "path" => "one.txt",
        "old" => "one\n",
        "new" => "one\n"
      }),
      Scripted.complete(report("one"))
    ])
  end

  test "a rejected no-op edit does not discard independently verified effects", ctx do
    File.write!(Path.join(ctx.root, "unrelated.txt"), "keep my work\n")

    plan =
      Plan.new(id: "one", task: "Create one.txt", paths: ["one.txt"], tools: ["edit", "write"])

    factory = fn _, _ ->
      provider = noop_provider()

      {:ok,
       [provider: provider, model: "test:model", tools: [Lemieux.Tools.Edit, Lemieux.Tools.Write]]}
    end

    assert {:ok, group} = Writers.start(ctx.parent, [plan], options(factory, ctx))
    assert {:ok, %{status: :ready} = result} = Writers.await(group)
    assert {:ok, _} = Writers.integrate(group, digests(result), :owner)
    assert File.read!(Path.join(ctx.root, "one.txt")) == "one\n"
    assert :ok = Writers.close(group, :owner)
  end

  test "a denied no-op edit remains a hard failure", ctx do
    plan =
      Plan.new(id: "one", task: "Create one.txt", paths: ["one.txt"], tools: ["edit", "write"])

    factory = fn _, _ ->
      provider = noop_provider()

      {:ok,
       [
         provider: provider,
         model: "test:model",
         tools: [Lemieux.Tools.Edit, Lemieux.Tools.Write],
         hooks: [
           before_tool_call: fn call, _ ->
             if call.name == "edit", do: {:deny, "host denied edit"}, else: :allow
           end
         ]
       ]}
    end

    assert {:ok, group} = Writers.start(ctx.parent, [plan], options(factory, ctx))
    assert {:ok, %{status: :failed, writers: [writer]}} = Writers.await(group)
    assert writer.error == :failed_effect
    assert {:error, :not_ready} = Writers.integrate(group, [writer.artifact.digest], :owner)
    assert :ok = Writers.close(group, :owner)
  end

  test "a refused unread overwrite can be corrected before independent verification", ctx do
    factory = fn _, workspace ->
      provider =
        Scripted.new([
          write_original("unread"),
          fn _request ->
            assert File.read!(Path.join(workspace.cwd, "original.txt")) == "original\n"
            Scripted.tool_call("read", "read", %{"path" => "original.txt"})
          end,
          write_original("write"),
          Scripted.complete(report("updated"))
        ])

      {:ok,
       [provider: provider, model: "test:model", tools: [Lemieux.Tools.Read, Lemieux.Tools.Write]]}
    end

    assert_updated(ctx, factory)
  end

  test "a refused stale overwrite can be corrected by reading the new file state", ctx do
    factory = fn _, workspace ->
      provider =
        Scripted.new([
          Scripted.tool_call("read-old", "read", %{"path" => "original.txt"}),
          fn _request ->
            File.write!(Path.join(workspace.cwd, "original.txt"), "formatted\n")

            write_original("stale")
          end,
          fn _request ->
            assert File.read!(Path.join(workspace.cwd, "original.txt")) == "formatted\n"
            Scripted.tool_call("read-new", "read", %{"path" => "original.txt"})
          end,
          write_original("write"),
          Scripted.complete(report("updated"))
        ])

      {:ok,
       [provider: provider, model: "test:model", tools: [Lemieux.Tools.Read, Lemieux.Tools.Write]]}
    end

    assert_updated(ctx, factory)
  end

  defp write_original(id) do
    Scripted.tool_call(id, "write", %{"path" => "original.txt", "content" => "changed\n"})
  end

  defp check_original(cwd) do
    assert File.read!(Path.join(cwd, "original.txt")) == "changed\n"
    {:ok, %{"status" => "passed", "check" => "updated original"}}
  end

  defp start_update(ctx, factory) do
    plan =
      Plan.new(
        id: "one",
        task: "Update original",
        paths: ["original.txt"],
        tools: ["read", "write"]
      )

    opts =
      Keyword.merge(options(factory, ctx),
        verify: fn workspace, _, _ -> check_original(workspace.cwd) end,
        checks: &check_original/1
      )

    assert {:ok, group} = Writers.start(ctx.parent, [plan], opts)
    group
  end

  defp assert_updated(ctx, factory) do
    group = start_update(ctx, factory)
    assert {:ok, %{status: :ready} = result} = Writers.await(group)
    assert {:ok, _} = Writers.integrate(group, digests(result), :owner)
    assert File.read!(Path.join(ctx.root, "original.txt")) == "changed\n"
    assert :ok = Writers.close(group, :owner)
  end

  # The verifier never runs after a failed mutation. Check the retry inside
  # the final request, while the writer still owns the workspace.
  defp after_retry(owner, path, call_id, answer) do
    fn request ->
      result =
        Enum.find(
          request.entries,
          &(&1.type == :tool_result and &1.payload["call_id"] == call_id)
        )

      send(owner, {:retried, result, File.read(path)})
      Scripted.complete(report(answer))
    end
  end

  defp assert_failed_after_retry(group, expected) do
    assert {:ok, %{status: :failed, writers: [writer]}} = Writers.await(group)
    assert writer.error == :failed_effect

    assert_receive {:retried, %{payload: %{"error" => false, "outcome" => "success"}},
                    {:ok, ^expected}}

    assert :ok = Writers.close(group, :owner)
  end

  test "a host-denied write cannot be redeemed by a later successful write", ctx do
    owner = self()
    plan = Plan.new(id: "one", task: "Create one", paths: ["one.txt"], tools: ["write"])

    factory = fn _, workspace ->
      provider =
        Scripted.new([
          Scripted.tool_call("denied", "write", %{"path" => "one.txt", "content" => "one\n"}),
          Scripted.tool_call("allowed", "write", %{"path" => "one.txt", "content" => "one\n"}),
          after_retry(owner, Path.join(workspace.cwd, "one.txt"), "allowed", "one")
        ])

      {:ok,
       [
         provider: provider,
         model: "test:model",
         tools: [Lemieux.Tools.Write],
         hooks: [
           before_tool_call: fn call, _ ->
             if call.id == "denied", do: {:deny, "host denied"}, else: :allow
           end
         ]
       ]}
    end

    assert {:ok, group} = Writers.start(ctx.parent, [plan], options(factory, ctx))
    assert_failed_after_retry(group, "one\n")
  end

  test "an actual filesystem write failure remains fatal after a later successful write", ctx do
    owner = self()

    factory = fn _, workspace ->
      path = Path.join(workspace.cwd, "original.txt")

      provider =
        Scripted.new([
          Scripted.tool_call("read", "read", %{"path" => "original.txt"}),
          fn _request ->
            File.chmod!(path, 0o400)

            write_original("unwritable")
          end,
          fn _request ->
            assert File.read!(path) == "original\n"
            File.chmod!(path, 0o600)

            write_original("write")
          end,
          after_retry(owner, path, "write", "updated")
        ])

      {:ok,
       [provider: provider, model: "test:model", tools: [Lemieux.Tools.Read, Lemieux.Tools.Write]]}
    end

    group = start_update(ctx, factory)
    assert_failed_after_retry(group, "changed\n")
  end

  test "repository aliases resolve consistently and cannot disguise an inside lease directory",
       ctx do
    root_alias = Path.join(ctx.tmp_dir, "root-alias")
    outside_alias = Path.join(ctx.tmp_dir, "outside-alias")
    File.ln_s!(ctx.root, root_alias)
    File.ln_s!(ctx.tmp_dir, outside_alias)

    assert {Worktree, state} =
             Worktree.new(
               root: root_alias,
               directory: Path.join(outside_alias, "leases")
             )

    assert state.root == ctx.root
    assert state.directory == Path.join(ctx.tmp_dir, "leases")

    assert_raise ArgumentError, fn ->
      Worktree.new(root: ctx.root, directory: Path.join(root_alias, "leases"))
    end
  end

  test "a writer attempting an out-of-scope write fails the group", ctx do
    plan = Plan.new(id: "one", task: "write", paths: ["allowed.txt"], tools: ["write"])

    factory = fn _, _ ->
      {:ok,
       [
         provider:
           Scripted.new([
             Scripted.tool_call("bad", "write", %{
               "path" => "unauthorized.txt",
               "content" => "bad"
             }),
             Scripted.complete(report("done"))
           ]),
         model: "test:model",
         tools: [Lemieux.Tools.Write]
       ]}
    end

    {:ok, group} = Writers.start(ctx.parent, [plan], options(factory, ctx))
    assert {:ok, %{status: :failed}} = Writers.await(group)
    refute File.exists?(Path.join(ctx.root, "unauthorized.txt"))
    assert {:error, :not_ready} = Writers.integrate(group, [], :owner)
    assert :ok = Writers.close(group, :owner)
  end

  test "the parent and replacement writer providers consume one allowance", ctx do
    assert {:ok, _} = Session.await(ctx.parent, "parent work")
    {group, result} = ready(ctx)
    assert result.budget.requests == 3
    assert Session.budget(ctx.parent).job.requests == 3
    assert :ok = Writers.close(group, :owner)
  end

  test "stale HEAD refuses integration without changing the user's checkout", ctx do
    {group, result} = ready(ctx)

    git(ctx.root, [
      "commit",
      "--quiet",
      "--allow-empty",
      "-m",
      "new revision"
    ])

    assert {:error, :stale_base} = Writers.integrate(group, digests(result), :owner)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert :ok = Writers.close(group, :owner)
  end

  test "dirty touched files and forged artifact digests are refused", ctx do
    {group, result} = ready(ctx)
    assert {:error, :unreviewed_artifact} = Writers.integrate(group, ["guessed"], :owner)
    File.write!(Path.join(ctx.root, "one.txt"), "my unsaved edit")

    assert {:error, {:dirty_paths, ["one.txt"]}} =
             Writers.integrate(group, digests(result), :owner)

    assert File.read!(Path.join(ctx.root, "one.txt")) == "my unsaved edit"
    assert :ok = Writers.close(group, :owner)
  end

  test "staged accepted paths are dirty even when the working copy matches HEAD", ctx do
    {group, result} = ready(ctx)
    path = Paths.file!(ctx.root, "one.txt", "user staged work\n")
    git(ctx.root, ["add", "one.txt"])
    File.rm!(path)
    index = File.read!(Path.join(ctx.root, ".git/index"))

    assert {:error, {:dirty_paths, ["one.txt"]}} =
             Writers.integrate(group, digests(result), :owner)

    refute File.exists?(path)
    assert File.read!(Path.join(ctx.root, ".git/index")) == index
    assert :ok = Writers.close(group, :owner)
  end

  test "staging an accepted path during candidate checks is refused before application", ctx do
    checks = fn _cwd ->
      path = Paths.file!(ctx.root, "one.txt", "late staged work\n")
      git(ctx.root, ["add", "one.txt"])
      File.rm!(path)
      {:ok, %{"status" => "passed", "check" => "candidate"}}
    end

    {group, result} = ready(ctx, checks: checks)

    assert {:error, {:dirty_paths, ["one.txt"]}} =
             Writers.integrate(group, digests(result), :owner)

    refute File.exists?(Path.join(ctx.root, "one.txt"))

    assert git(ctx.root, ["diff", "--cached", "--exit-code", "--", "original.txt"]) == ""
    assert git(ctx.root, ["show", ":one.txt"]) == "late staged work\n"

    assert :ok = Writers.close(group, :owner)
  end

  test "altered patch files invalidate the reviewed artifact", ctx do
    {group, result} = ready(ctx)
    File.write!(hd(result.writers).artifact.patch_path, "replaced patch")
    assert {:error, :artifact_changed} = Writers.integrate(group, digests(result), :owner)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert :ok = Writers.close(group, :owner)
  end

  test "candidate checks cannot replace the reviewed patch", ctx do
    checks = fn cwd ->
      File.write!(Path.join(cwd, "one.txt"), "unreviewed replacement\n")
      {:ok, %{"status" => "passed", "check" => "mutating candidate"}}
    end

    {group, result} = ready(ctx, checks: checks)
    assert {:error, :candidate_changed} = Writers.integrate(group, digests(result), :owner)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert :ok = Writers.close(group, :owner)
  end

  test "a retained patch reconstructs a pruned artifact tree without changing the user's index",
       ctx do
    File.write!(Path.join(ctx.root, "original.txt"), "staged edit\n")
    git(ctx.root, ["add", "original.txt"])
    File.write!(Path.join(ctx.root, "original.txt"), "unstaged edit\n")
    index_path = Path.join(ctx.root, ".git/index")
    index = File.read!(index_path)
    {group, result} = ready(ctx)
    artifact = hd(result.writers).artifact
    <<prefix::binary-size(2), rest::binary>> = artifact.tree
    object_path = Path.join([ctx.root, ".git", "objects", prefix, rest])
    assert :ok = File.rm(object_path)
    refute Git.object?(ctx.root, artifact.tree)

    assert {:ok, %{status: :integrated}} = Writers.integrate(group, digests(result), :owner)
    assert File.read!(Path.join(ctx.root, "one.txt")) == "one\n"
    assert File.read!(Path.join(ctx.root, "original.txt")) == "unstaged edit\n"
    assert File.read!(index_path) == index
    assert Git.object?(ctx.root, artifact.tree)
    assert :ok = Writers.close(group, :owner)
  end

  test "a scoped writer cannot follow a symlink into the primary checkout", ctx do
    plan = Plan.new(id: "one", task: "write", paths: ["alias/"], tools: ["write"])

    factory = fn _, workspace ->
      File.ln_s!(ctx.root, Path.join(workspace.cwd, "alias"))

      {:ok,
       [
         provider:
           Scripted.new([
             Scripted.tool_call("write", "write", %{
               "path" => "alias/original.txt",
               "content" => "escaped write"
             }),
             Scripted.complete(report("one"))
           ]),
         model: "test:model",
         tools: [Lemieux.Tools.Write]
       ]}
    end

    {:ok, group} = Writers.start(ctx.parent, [plan], options(factory, ctx))
    assert {:ok, %{status: :failed}} = Writers.await(group)
    assert File.read!(Path.join(ctx.root, "original.txt")) == "original\n"
    assert :ok = Writers.close(group, :owner)
  end

  test "ignored host files and generated check output do not prevent reviewed integration", ctx do
    File.write!(Path.join(ctx.root, ".gitignore"), "_build/\n.env\n")
    git(ctx.root, ["add", ".gitignore"])

    git(ctx.root, [
      "commit",
      "--quiet",
      "-m",
      "ignore build and credentials"
    ])

    {Worktree, state} = ctx.workspace
    ctx = %{ctx | workspace: Worktree.new(root: ctx.root, directory: state.directory)}
    File.write!(Path.join(ctx.root, ".env"), "host private configuration\n")
    Paths.write(ctx.root, "_build/cache", "host cache")

    generate = fn cwd ->
      if cwd != ctx.root do
        Paths.write(cwd, "_build/cache", "generated by check")
      end

      {:ok, %{"status" => "passed", "check" => "generated build output"}}
    end

    {group, result} =
      ready(ctx,
        verify: fn workspace, _, _ -> generate.(workspace.cwd) end,
        checks: generate
      )

    assert {:ok, %{status: :integrated}} = Writers.integrate(group, digests(result), :owner)
    assert File.read!(Path.join(ctx.root, ".env")) == "host private configuration\n"
    assert File.read!(Path.join(ctx.root, "_build/cache")) == "host cache"
    assert File.read!(Path.join(ctx.root, "one.txt")) == "one\n"
    assert :ok = Writers.close(group, :owner)
  end

  test "failed post-application checks roll back accepted paths and preserve unrelated edits",
       ctx do
    checks = fn cwd ->
      assert File.read!(Path.join(cwd, "one.txt")) == "one\n"

      if cwd == ctx.root,
        do: {:error, :project_check_failed},
        else: {:ok, %{"status" => "passed", "check" => "candidate"}}
    end

    {group, result} = ready(ctx, checks: checks)
    assert {:error, :project_check_failed} = Writers.integrate(group, digests(result), :owner)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert File.read!(Path.join(ctx.root, "unrelated.txt")) == "keep my work\n"
    assert :ok = Writers.close(group, :owner)
  end

  test "an ignored deliverable is a capture failure and remains available for inspection", ctx do
    plan = Plan.new(id: "one", task: "write", paths: ["one.txt"], tools: ["write"])
    {module, state} = ctx.workspace

    task =
      Task.async(fn ->
        {:ok, workspace} = module.prepare(state, "ignored-fixture", plan)
        File.write!(Path.join(workspace.cwd, ".gitignore"), "one.txt\n")
        File.write!(Path.join(workspace.cwd, "one.txt"), "ignored effect\n")
        result = %{session_id: "fixture", entries: [], report: JSON.decode!(report("one"))}
        evidence = %{"status" => "passed", "check" => "fixture"}
        {workspace, module.export(state, workspace, plan, result, evidence)}
      end)

    monitor = Process.monitor(task.pid)

    assert {workspace, {:error, {:uncaptured_files, [%{path: "one.txt", why: :ignored}]}}} =
             Task.await(task, :infinity)

    assert_receive {:DOWN, ^monitor, :process, _, :normal}

    assert {:ok, [%{"result" => "{:error, :uncaptured_work}"}]} = Worktree.reap(ctx.workspace)
    assert File.read!(Path.join(workspace.cwd, "one.txt")) == "ignored effect\n"
    assert :ok = module.release(state, workspace)
  end

  defp held_factory do
    observer = self()

    fn _plan, workspace ->
      send(observer, {:factory_waiting, self(), workspace.cwd})

      receive do
        :finish -> {:error, :should_not_finish}
      after
        60_000 -> raise "factory fixture not released"
      end
    end
  end

  test "cancellation during preparation kills the factory and releases only its owned worktree",
       ctx do
    permission = start_supervised!({Agent, fn -> :allow end})
    plan = Plan.new(id: "one", task: "work", paths: ["one.txt"], tools: ["write"])

    opts =
      Keyword.put(options(held_factory(), ctx), :authorize, fn action, _context, principal ->
        cond do
          principal != :owner -> {:error, :unauthorized}
          action == :cancel and Agent.get(permission, & &1) == :deny -> {:error, :revoked}
          true -> :ok
        end
      end)

    {:ok, group} = Writers.start(ctx.parent, [plan], opts)
    assert_receive {:factory_waiting, worker, cwd}
    monitor = Process.monitor(worker)
    assert File.exists?(cwd)
    assert {:error, :unauthorized} = Writers.cancel(group, :stranger)

    assert {:ok, %{rows: [%{kind: :agent, agent_type: :writer} = row]}} =
             Tasks.snapshot(ctx.parent)

    assert row.cancel_label == "Cancel writer batch"
    Agent.update(permission, fn _ -> :deny end)
    assert {:error, :revoked} = Tasks.action(ctx.parent, row.id, :cancel)
    assert Process.alive?(worker)
    assert File.exists?(cwd)
    Agent.update(permission, fn _ -> :allow end)
    assert :ok = Tasks.action(ctx.parent, row.id, :cancel)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert {:ok, %{status: :cancelled, budget: %{requests: 0}}} = Writers.await(group)
    refute File.exists?(cwd)
    assert File.read!(Path.join(ctx.root, "original.txt")) == "original\n"
    assert :ok = Writers.close(group, :owner)
  end

  defp held_writer(turns) do
    observer = self()

    fn _plan, workspace ->
      hold = fn _request ->
        send(observer, {:provider_waiting, self(), workspace.cwd})

        receive do
          :finish -> Scripted.complete(report("one"))
        after
          60_000 -> raise "writer fixture not released"
        end
      end

      provider = Scripted.new(turns ++ [hold])
      {:ok, [provider: provider, model: "test:model", tools: [Lemieux.Tools.Write]]}
    end
  end

  test "coordinator loss cleans a held writer and removes the parent's busy registration", ctx do
    plan = Plan.new(id: "one", task: "work", paths: ["one.txt"], tools: ["write"])
    {:ok, group} = Writers.start(ctx.parent, [plan], options(held_writer([]), ctx))
    assert_receive {:provider_waiting, provider_worker, cwd}
    monitor = Process.monitor(provider_worker)
    custody = :sys.get_state(group.pid).custody
    custody_monitor = Process.monitor(custody)
    assert Session.info(ctx.parent).status == :busy
    Process.exit(group.pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^provider_worker, _}
    assert_receive {:DOWN, ^custody_monitor, :process, ^custody, _}
    Sync.state(ctx.parent, &(&1.subagent_groups == %{}))
    assert Session.info(ctx.parent).status == :idle
    refute File.exists?(cwd)
  end

  test "the composed deadline cancels held preparation without spending", ctx do
    clock = start_supervised!(Manual)
    plan = Plan.new(id: "one", task: "work", paths: ["one.txt"], tools: ["write"])

    opts = options(held_factory(), ctx) |> Keyword.merge(clock: clock, timeout_ms: 60_000)
    {:ok, group} = Writers.start(ctx.parent, [plan], opts)
    assert_receive {:factory_waiting, _worker, cwd}
    Manual.advance(clock, 60_000, settle: group.pid)
    assert {:ok, %{status: :timed_out, budget: %{requests: 0}}} = Writers.await(group)
    refute File.exists?(cwd)
    assert :ok = Writers.close(group, :owner)
  end

  test "complete critical findings survive cleanup and remain tied to the transcript", ctx do
    findings = [
      %{"path" => "original.txt", "finding" => "critical detail " <> String.duplicate("x", 4000)}
    ]

    {group, %{writers: [writer]}} =
      ready(ctx,
        report:
          JSON.encode!(%{
            "summary" => "one",
            "critical_findings" => findings,
            "uncertainties" => ["needs review"]
          })
      )

    artifact = writer.artifact
    assert {:ok, saved} = JSON.decode(File.read!(artifact.report_path))
    assert saved["report"]["critical_findings"] == findings
    assert saved["report"]["uncertainties"] == ["needs review"]
    assert saved["transcript_id"] == writer.transcript_id

    assert {:ok, [%{type: :session} | [_ | _] = entries]} =
             Lemieux.Store.read(ctx.store, writer.transcript_id)

    assert saved["entry_ids"] == Enum.map(entries, & &1.id)
    assert :ok = Writers.close(group, :owner)
    assert File.exists?(artifact.patch_path)
    assert JSON.decode!(File.read!(artifact.report_path)) == saved
  end

  test "a complete JSON fence preserves the report, raw answer and reviewed patch", ctx do
    body = report("literal ``` in this summary")
    answer = " \t\r\n```json\r\n" <> body <> "\r\n```\n"
    {group, %{writers: [writer]}} = ready(ctx, report: answer)
    assert :ok = Artifact.verify(writer.artifact)
    saved = writer.artifact.report_path |> File.read!() |> JSON.decode!()
    assert saved["report"] == JSON.decode!(body)
    assert {:ok, entries} = Lemieux.Store.read(ctx.store, writer.transcript_id)

    assert Enum.any?(
             entries,
             &(&1.type == :assistant and
                 &1.payload["content"] == [%{"type" => "text", "text" => answer}])
           )

    assert {:ok, %{status: :integrated}} =
             Writers.integrate(group, [writer.artifact.digest], :owner)

    assert File.read!(Path.join(ctx.root, "one.txt")) == "one\n"
    assert :ok = Writers.close(group, :owner)
  end

  test "ambiguous fences, other languages and invalid reports cannot qualify a writer", ctx do
    body = report("one")
    fenced = "```json\n" <> body <> "\n```"

    for answer <- [
          "after review\n" <> fenced,
          fenced <> "\nmore",
          fenced <> "\n" <> fenced,
          "```\n" <> body <> "\n```",
          "```JSON\n" <> body <> "\n```",
          "```json\n{\"summary\":1}\n```",
          "```json\nnull\n```"
        ] do
      {group, %{status: :failed, writers: [writer]}} = writer_result(ctx, report: answer)
      assert writer.status == :failed
      assert {:error, :not_ready} = Writers.integrate(group, [], :owner)
      assert :ok = Writers.close(group, :owner)
    end
  end

  test "ungranted shell tools are refused before any writer inference", ctx do
    plan = Plan.new(id: "one", task: "work", paths: ["one.txt"], tools: ["bash"])

    factory = fn _, _ ->
      {:ok, [provider: Scripted.new([]), model: "test:model", tools: [Lemieux.Tools.Bash]]}
    end

    {:ok, group} = Writers.start(ctx.parent, [plan], options(factory, ctx))

    assert {:ok,
            %{
              status: :failed,
              writers: [%{error: :tool_permissions_not_granted}],
              budget: %{requests: 0}
            }} = Writers.await(group)

    assert :ok = Writers.close(group, :owner)
  end

  test "scope validation includes filesystem ancestor and case collisions", ctx do
    assert_raise ArgumentError, fn ->
      Plan.new(id: "x", task: "x", paths: ["../escape"], tools: ["write"])
    end

    assert_raise ArgumentError, fn ->
      Plan.new(id: "x", task: "x", paths: [".Git/config"], tools: ["write"])
    end

    assert {:error, :invalid_briefs} = Writers.start(ctx.parent, [:bad], [])
    left = Plan.new(id: "one", task: "one", paths: ["A"], tools: ["write"])
    right = Plan.new(id: "two", task: "two", paths: ["a/child"], tools: ["write"])

    assert {:error, {:overlapping_scopes, "one", "two"}} =
             Writers.start(ctx.parent, [left, right], [])
  end

  test "orphan leases are durably reaped while live owners and artifacts are retained", ctx do
    plan = Plan.new(id: "one", task: "one", paths: ["one.txt"], tools: ["write"])
    {module, state} = ctx.workspace
    assert {:ok, live} = module.prepare(state, "live", plan)
    assert {:ok, receipts} = Worktree.reap(ctx.workspace)
    assert [%{"id" => live_id, "result" => "{:locked," <> _}] = receipts
    assert live.id == live_id
    assert File.exists?(live.cwd)
    assert :ok = module.release(state, live)
    owner = Task.async(fn -> module.prepare(state, "orphan", plan) end)
    monitor = Process.monitor(owner.pid)
    assert {:ok, orphan} = Task.await(owner)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    assert File.exists?(orphan.cwd)
    assert {:ok, receipts} = Worktree.reap(ctx.workspace)
    assert %{"id" => orphan.id, "result" => ":ok"} in receipts
    refute File.exists?(orphan.cwd)

    assert {:ok, %{value: %{"status" => "released"}}} =
             Journal.read(state.journal, orphan.lease.key)

    captured =
      Task.async(fn ->
        {:ok, workspace} = module.prepare(state, "captured", plan)
        File.write!(Path.join(workspace.cwd, "one.txt"), "one\n")
        result = %{session_id: "fixture", entries: [], report: JSON.decode!(report("one"))}
        evidence = %{"status" => "passed", "check" => "fixture"}
        {:ok, artifact} = module.export(state, workspace, plan, result, evidence)
        {workspace, artifact}
      end)

    monitor = Process.monitor(captured.pid)
    {workspace, artifact} = Task.await(captured, :infinity)
    assert_receive {:DOWN, ^monitor, :process, _, :normal}
    assert {:ok, [%{"id" => reaped, "result" => ":ok"}]} = Worktree.reap(ctx.workspace)
    assert reaped == workspace.id
    refute File.exists?(workspace.cwd)
    assert :ok = Artifact.verify(artifact)
    assert {:ok, []} = Worktree.reap(ctx.workspace)
    assert File.read!(Path.join(ctx.root, "original.txt")) == "original\n"
  end

  test "factory options cannot replace the parent's inclusive ledger", ctx do
    {:ok, parent} =
      Lemieux.start_session(
        supervisor: ctx.runtime,
        store: ctx.store,
        cwd: ctx.root,
        provider: Scripted.new([]),
        model: "test:model",
        tools: [],
        job_limits: [max_requests: 1]
      )

    other_budget = start_supervised!({Lemieux.JobBudget, max_requests: 100})
    plan = Plan.new(id: "one", task: "one", paths: ["one.txt"], tools: ["write"])

    factory = fn _, _ ->
      {:ok,
       [
         provider:
           Scripted.new([
             Scripted.tool_call("write", "write", %{"path" => "one.txt", "content" => "one\n"}),
             Scripted.complete(report("one"))
           ]),
         model: "test:model",
         tools: [Lemieux.Tools.Write],
         job_budget: other_budget,
         job_limits: [max_requests: 100]
       ]}
    end

    {:ok, group} = Writers.start(parent, [plan], options(factory, ctx))
    assert {:ok, %{status: :failed, budget: %{requests: 1}}} = Writers.await(group)
    assert %{requests: 0} = Lemieux.JobBudget.snapshot(other_budget)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert :ok = Writers.close(group, :owner)
  end

  test "revoked dispatch authority stops before a writer model request", ctx do
    plan = Plan.new(id: "one", task: "one", paths: ["one.txt"], tools: ["write"])
    provider = Scripted.new([Scripted.complete(report("one"))])

    factory = fn _, _ ->
      {:ok, [provider: provider, model: "test:model", tools: [Lemieux.Tools.Write]]}
    end

    authorize = fn
      :dispatch, _, _ -> {:error, :revoked}
      _, _, :owner -> :ok
    end

    opts = options(factory, ctx) |> Keyword.put(:authorize, authorize)
    {:ok, group} = Writers.start(ctx.parent, [plan], opts)
    assert {:ok, %{status: :failed, budget: %{requests: 0}}} = Writers.await(group)
    assert Scripted.requests(provider) == []
    assert :ok = Writers.close(group, :owner)
  end

  test "timed-out observers withdraw without cancelling held work", ctx do
    plan = Plan.new(id: "one", task: "one", paths: ["one.txt"], tools: ["write"])

    {:ok, group} = Writers.start(ctx.parent, [plan], options(held_factory(), ctx))
    assert_receive {:factory_waiting, _, _}
    assert {:error, :timeout} = Writers.await(group, 0)
    assert {:ok, %{status: :running}} = Writers.snapshot(group)
    assert :sys.get_state(group.pid).waiters == %{}
    assert :ok = Writers.cancel(group, :owner)
    assert :ok = Writers.close(group, :owner)
  end

  defp work_owner do
    {owner, ref} = spawn_monitor(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> send(owner, :stop) end)
    {owner, ref}
  end

  test "generic work registrations refuse replacement and clear dead owners", ctx do
    {owner, monitor} = work_owner()
    assert :ok = Session.register_work_owner(ctx.parent, "work", owner)
    assert {:error, :already_registered} = Session.register_work_owner(ctx.parent, "work", self())
    assert Session.info(ctx.parent).status == :busy
    send(owner, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}
    Sync.state(ctx.parent, &(&1.subagent_groups == %{}))
    assert Session.info(ctx.parent).status == :idle
    assert :ok = Session.unregister_work_owner(ctx.parent, "work")
  end

  test "failed verification retains the full patch and critical findings without allowing integration",
       ctx do
    verify = fn _, _, _ -> {:error, :project_tests_failed} end

    report =
      JSON.encode!(%{
        "summary" => "one",
        "critical_findings" => ["important finding"],
        "uncertainties" => []
      })

    {group, result} = writer_result(ctx, report: report, verify: verify)
    assert %{status: :failed, writers: [writer]} = result
    assert writer.error == {:verification_failed, :project_tests_failed}
    assert writer.artifact.verification["status"] == "failed"
    saved = writer.artifact.report_path |> File.read!() |> JSON.decode!()
    assert saved["report"]["critical_findings"] == ["important finding"]
    assert File.read!(writer.artifact.patch_path) =~ "+one"
    assert {:error, :not_ready} = Writers.integrate(group, [writer.artifact.digest], :owner)
    assert :ok = Writers.close(group, :owner)
  end

  test "cold cleanup retains changed leases without a saved patch", ctx do
    plan = Plan.new(id: "one", task: "one", paths: ["one.txt"], tools: ["write"])
    {module, state} = ctx.workspace

    owner =
      Task.async(fn ->
        {:ok, workspace} = module.prepare(state, "orphan", plan)
        File.write!(Path.join(workspace.cwd, "one.txt"), "unfinished change")
        workspace
      end)

    monitor = Process.monitor(owner.pid)
    workspace = Task.await(owner)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    assert {:ok, receipts} = Worktree.reap(ctx.workspace)
    assert %{"id" => workspace.id, "result" => "{:error, :uncaptured_work}"} in receipts
    assert File.read!(Path.join(workspace.cwd, "one.txt")) == "unfinished change"
    # Explicit fixture cleanup after inspecting the retained work.
    assert :ok = module.release(state, workspace)
  end

  test "cancellation after a file effect preserves an unverified patch before cleanup", ctx do
    plan = Plan.new(id: "one", task: "one", paths: ["one.txt"], tools: ["write"])
    write = Scripted.tool_call("write", "write", %{"path" => "one.txt", "content" => "one\n"})
    {:ok, group} = Writers.start(ctx.parent, [plan], options(held_writer([write]), ctx))
    assert_receive {:provider_waiting, _, _}
    assert :ok = Writers.cancel(group, :owner)
    assert {:ok, %{status: :cancelled, writers: [writer]}} = Writers.await(group)
    assert writer.artifact.verification["status"] == "unverified"
    assert File.read!(writer.artifact.patch_path) =~ "+one"
    saved = writer.artifact.report_path |> File.read!() |> JSON.decode!()
    assert saved["report"]["critical_findings_unavailable"]
    assert :ok = Writers.close(group, :owner)
  end

  test "a cancelled owner's late release cannot erase a newer registration", ctx do
    {old, old_ref} = work_owner()
    {new, new_ref} = work_owner()

    assert :ok = Session.register_work_owner(ctx.parent, "reused", old)
    assert :ok = Session.cancel(ctx.parent)
    assert :ok = Session.register_work_owner(ctx.parent, "reused", new)
    assert {:error, :owner_changed} = Session.unregister_work_owner(ctx.parent, "reused", old)
    assert Session.info(ctx.parent).status == :busy
    assert :ok = Session.unregister_work_owner(ctx.parent, "reused", new)
    send(old, :stop)
    send(new, :stop)
    assert_receive {:DOWN, ^old_ref, :process, ^old, :normal}
    assert_receive {:DOWN, ^new_ref, :process, ^new, :normal}
    assert Session.info(ctx.parent).status == :idle
  end

  test "a dead integration guardian does not hang stop_guard or hold the integration lock", ctx do
    {group, integration, worker, guardian} = held_integration(ctx)
    Sync.kill_and_wait(guardian)
    send(worker, :finish)

    assert {:ok, %{status: :integrated}} = Task.await(integration, :infinity)
    assert File.read!(Path.join(ctx.root, "one.txt")) == "one\n"

    # Integration lock was released so a follow-up check does not see a stuck lock.
    {Worktree, state} = ctx.workspace
    assert {:ok, lock} = Journal.lock(state.journal, "integration")
    assert :ok = Journal.unlock(state.journal, "integration", lock)
    assert :ok = Writers.close(group, :owner)
  end

  test "cancelling an in-flight integration waits for guardian rollback before returning", ctx do
    {group, integration, _worker, guardian} = held_integration(ctx)

    # Hold rollback until cancel has stopped the worker and started waiting for the guardian.
    :erlang.suspend_process(guardian)

    cancel =
      try do
        cancel = Task.async(fn -> Writers.cancel(group, :owner) end)
        wait_for_monitor(group.pid, guardian)
        assert File.read!(Path.join(ctx.root, "one.txt")) == "one\n"
        assert Task.yield(cancel, 0) == nil
        cancel
      after
        :erlang.resume_process(guardian)
      end

    assert :ok = Task.await(cancel)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert File.read!(Path.join(ctx.root, "original.txt")) == "original\n"
    assert {:error, :cancelled} = Task.await(integration)
    assert :ok = Writers.close(group, :owner)
  end

  defp held_integration(ctx) do
    owner = self()

    checks = fn cwd ->
      if cwd == ctx.root do
        send(owner, {:applied_to_root, self()})

        receive do
          :finish -> {:ok, %{"status" => "passed", "check" => "guardian exit"}}
        after
          60_000 -> {:error, :fixture_expired}
        end
      else
        {:ok, %{"status" => "passed", "check" => "candidate"}}
      end
    end

    {group, result} = ready(ctx, checks: checks)
    integration = Task.async(fn -> Writers.integrate(group, digests(result), :owner) end)
    assert_receive {:applied_to_root, worker}
    assert File.read!(Path.join(ctx.root, "one.txt")) == "one\n"

    # The worker reports the candidate first, then the transaction. The coordinator
    # prepends each guard, but a spawned guard may not be monitoring the worker yet.
    Sync.state(group.pid, &(length(&1.integration_guards) == 2))
    [transaction, _candidate] = :sys.get_state(group.pid).integration_guards
    wait_for_monitor(transaction, worker)
    {group, integration, worker, transaction}
  end

  @tag capture_log: true
  test "concurrent parent and budget exit during cleanup still replies to waiters", ctx do
    plan = Plan.new(id: "one", task: "work", paths: ["one.txt"], tools: ["write"])

    {:ok, group} = Writers.start(ctx.parent, [plan], options(held_factory(), ctx))
    assert_receive {:factory_waiting, _, _}
    waiter = Task.async(fn -> Writers.await(group) end)
    Sync.state(group.pid, &(map_size(&1.waiters) == 1))

    budget = Session.delegation_context(ctx.parent).job_budget
    _ = :sys.get_state(budget)
    _ = :sys.get_state(ctx.parent)
    :sys.suspend(budget)
    :sys.suspend(ctx.parent)

    send(group.pid, {:parent_cancel, :test})

    wait_for_call(budget)
    Sync.kill_and_wait(budget)

    parent = ctx.parent
    wait_for_call(parent)
    Sync.kill_and_wait(parent)

    assert {:ok, %{status: :cancelled, budget: nil}} = Task.await(waiter)
    assert Process.alive?(group.pid)
    assert :ok = Writers.close(group, :owner)
  end

  defp wait_for_call(pid) do
    wait_for(pid, :messages, &match?({:"$gen_call", _from, _req}, &1))
  end

  defp wait_for_monitor(pid, target) do
    wait_for(pid, :monitors, &(&1 == {:process, target}))
  end

  defp wait_for(pid, key, predicate, attempts \\ 500)

  defp wait_for(pid, key, predicate, attempts) when attempts > 0 do
    {^key, items} = Process.info(pid, key)

    unless Enum.any?(items, predicate) do
      Process.sleep(10)
      wait_for(pid, key, predicate, attempts - 1)
    end
  end

  defp wait_for(pid, key, _predicate, 0) do
    flunk("timed out waiting for #{key} of #{inspect(pid)}")
  end

  test "Custody.captured/2 calls custody with an infinite timeout" do
    owner = self()

    server =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:captured, "writer-1"}} ->
            send(owner, :received_captured)
            GenServer.reply(from, :ok)
        end
      end)

    assert :ok = Custody.captured(server, "writer-1")
    assert_receive :received_captured

    {:ok, {Custody, [abstract_code: {:raw_abstract_v1, forms}]}} =
      :beam_lib.chunks(:code.which(Custody), [:abstract_code])

    {:function, _, :captured, 2, clauses} =
      Enum.find(forms, &match?({:function, _, :captured, 2, _}, &1))

    assert [{:clause, _, [{:var, _, pid}, {:var, _, id}], [], [call]}] = clauses

    assert {:call, _, {:remote, _, {:atom, _, GenServer}, {:atom, _, :call}},
            [
              {:var, _, ^pid},
              {:tuple, _, [{:atom, _, :captured}, {:var, _, ^id}]},
              {:atom, _, :infinity}
            ]} = call
  end
end
