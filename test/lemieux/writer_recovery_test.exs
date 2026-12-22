defmodule Lemieux.WriterRecoveryTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  import LemieuxTest.WriterFixtures

  alias Lemieux.Jobs.Journal
  alias Lemieux.Session
  alias Lemieux.Writers
  alias Lemieux.Writers.Plan
  alias Lemieux.Writers.Worktree

  @moduletag :tmp_dir

  setup {LemieuxTest.WriterFixtures, :workspace}

  defmodule ObservingJournal do
    @behaviour Journal
    @impl true
    def read(state, key), do: Journal.read(state.journal, key)
    @impl true
    def write(state, key, revision, value) do
      result = Journal.write(state.journal, key, revision, value)
      if match?({:ok, _}, result), do: send(state.owner, {:transaction, key, value["status"]})
      result
    end

    @impl true
    def scan(state, prefix, cursor, limit), do: Journal.scan(state.journal, prefix, cursor, limit)
    @impl true
    def lock(state, key), do: Journal.lock(state.journal, key)
    @impl true
    def unlock(state, key, lock), do: Journal.unlock(state.journal, key, lock)
  end

  test "a crashed integration check releases the parent's busy registration", ctx do
    checks = fn _cwd -> exit(:intentional_check_failure) end
    {group, result} = ready(ctx, checks: checks)

    capture_log(fn ->
      assert {:error, {:integration_interrupted, :intentional_check_failure}} =
               Writers.integrate(group, digests(result), :owner)

      assert Session.info(ctx.parent).status == :idle
      assert {:ok, %{status: :failed}} = Writers.snapshot(group)
      refute File.exists?(Path.join(ctx.root, "one.txt"))
      assert :ok = Writers.close(group, :owner)
    end)
  end

  test "a post-application check exit rolls back and identifies the transaction", ctx do
    checks = fn cwd ->
      if cwd == ctx.root,
        do: exit(:intentional_check_failure),
        else: {:ok, %{"status" => "passed", "check" => "candidate"}}
    end

    {group, result} = ready(ctx, checks: checks)

    assert {:error, {:integration_interrupted, key, {:exit, :intentional_check_failure}}} =
             Writers.integrate(group, digests(result), :owner)

    {_module, state} = ctx.workspace
    assert {:ok, %{value: %{"status" => "rolled_back"}}} = Journal.read(state.journal, key)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert File.read!(Path.join(ctx.root, "unrelated.txt")) == "keep my work\n"
    assert Session.info(ctx.parent).status == :idle
    assert {:ok, %{integration: %{"transaction_id" => ^key}}} = Writers.snapshot(group)
    assert :ok = Writers.close(group, :owner)
  end

  test "raised and thrown post-application checks roll back", ctx do
    for {kind, reason, crash} <- [
          {:error, %RuntimeError{message: "check crashed"}, fn -> raise "check crashed" end},
          {:throw, :check_thrown, fn -> throw(:check_thrown) end}
        ] do
      checks = fn cwd ->
        if cwd == ctx.root,
          do: crash.(),
          else: {:ok, %{"status" => "passed", "check" => "candidate"}}
      end

      {group, result} = ready(ctx, checks: checks)

      assert {:error, {:integration_interrupted, key, {^kind, ^reason}}} =
               Writers.integrate(group, digests(result), :owner)

      {_module, state} = ctx.workspace
      assert {:ok, %{value: %{"status" => "rolled_back"}}} = Journal.read(state.journal, key)
      refute File.exists?(Path.join(ctx.root, "one.txt"))
      assert :ok = Writers.close(group, :owner)
    end
  end

  test "a post-application exception preserves foreign edits and exposes blocked recovery", ctx do
    checks = fn cwd ->
      if cwd == ctx.root do
        File.write!(Path.join(cwd, "one.txt"), "foreign edit\n")
        raise "check crashed"
      end

      {:ok, %{"status" => "passed", "check" => "candidate"}}
    end

    {group, result} = ready(ctx, checks: checks)

    assert {:error,
            {:integration_unresolved, key,
             {:error, {:integration_interrupted, key, {:error, %RuntimeError{}}}},
             {:error, :foreign_changes}}} = Writers.integrate(group, digests(result), :owner)

    assert {:ok, %{integration: %{"transaction_id" => ^key}}} = Writers.snapshot(group)
    assert File.read!(Path.join(ctx.root, "one.txt")) == "foreign edit\n"
    assert {:error, :foreign_changes} = Worktree.recover(ctx.workspace, key)

    assert {:error, {:unresolved_integration, ^key}} =
             Writers.integrate(group, digests(result), :owner)

    assert :ok = Writers.close(group, :owner)
  end

  @tag timeout: :timer.minutes(3)
  test "cold runtime loss recovers prepared and applied transactions but retains committed work",
       ctx do
    for phase <- ["prepared", "applied", "rollback", "integrated"] do
      root = Path.join(Path.dirname(ctx.root), "cold-#{phase}")
      git(ctx.root, ["clone", "--quiet", ctx.root, root])
      File.chmod!(Path.join(root, "original.txt"), 0o600)
      index = File.read!(Path.join(root, ".git/index"))
      directory = Path.join(Path.dirname(ctx.root), "leases-#{phase}")
      adapter = Worktree.new(root: root, directory: directory)
      key = kill_runtime(root, directory, phase)

      assert :ok = Worktree.recover(adapter, key)
      {_module, state} = adapter
      assert {:ok, %{value: value}} = Journal.read(state.journal, key)

      if phase == "integrated" do
        assert value["status"] == "integrated"
        assert File.read!(Path.join(root, "original.txt")) == "updated\n"
        assert File.read!(Path.join(root, "one.txt")) == "one\n"
      else
        assert value["status"] == "rolled_back"
        assert File.read!(Path.join(root, "original.txt")) == "original\n"
        assert Bitwise.band(File.stat!(Path.join(root, "original.txt")).mode, 0o777) == 0o600
        refute File.exists?(Path.join(root, "one.txt"))
      end

      assert File.read!(Path.join(root, ".git/index")) == index
    end
  end

  test "cold recovery refuses foreign edits without changing either accepted path", ctx do
    {_module, state} = ctx.workspace
    key = kill_runtime(ctx.root, state.directory, "applied")
    File.write!(Path.join(ctx.root, "one.txt"), "foreign edit\n")
    assert {:error, :foreign_changes} = Worktree.recover(ctx.workspace, key)
    assert File.read!(Path.join(ctx.root, "one.txt")) == "foreign edit\n"
    assert File.read!(Path.join(ctx.root, "original.txt")) == "updated\n"
    assert {:ok, %{value: %{"status" => "blocked"}}} = Journal.read(state.journal, key)
  end

  test "cold recovery restores a mix of before and after images after partial application", ctx do
    {_module, state} = ctx.workspace
    key = kill_runtime(ctx.root, state.directory, "prepared")
    # Match the mode Worktree installs, independent of the caller's umask.
    path = Path.join(ctx.root, "one.txt")
    File.write!(path, "one\n")
    File.chmod!(path, 0o644)
    assert File.read!(Path.join(ctx.root, "original.txt")) == "original\n"
    assert :ok = Worktree.recover(ctx.workspace, key)
    assert File.read!(Path.join(ctx.root, "original.txt")) == "original\n"
    refute File.exists?(path)
  end

  test "rollback restores exact original bytes when Git normalizes line endings", ctx do
    File.write!(Path.join(ctx.root, ".gitattributes"), "original.txt text eol=crlf\n")
    git(ctx.root, ["add", ".gitattributes"])

    git(ctx.root, [
      "-c",
      "user.name=Fixture",
      "-c",
      "user.email=fixture@example.invalid",
      "commit",
      "--quiet",
      "-m",
      "fixture line endings"
    ])

    original = "original\r\n"
    File.write!(Path.join(ctx.root, "original.txt"), original)
    File.chmod!(Path.join(ctx.root, "original.txt"), 0o600)
    {_module, old_state} = ctx.workspace
    {module, state} = Worktree.new(root: ctx.root, directory: old_state.directory)
    plan = Plan.new(id: "one", task: "update", paths: ["original.txt"], tools: ["write"])
    assert {:ok, isolated} = module.prepare(state, "crlf-fixture", plan)
    File.write!(Path.join(isolated.cwd, "original.txt"), "updated\r\n")
    result = %{session_id: "fixture", entries: [], report: JSON.decode!(report("one"))}
    evidence = %{"status" => "passed", "check" => "fixture"}
    assert {:ok, artifact} = module.export(state, isolated, plan, result, evidence)
    assert :ok = module.release(state, isolated)

    checks = fn cwd ->
      if cwd == ctx.root do
        assert File.read!(Path.join(cwd, "original.txt")) == "updated\r\n"
        {:error, :project_check_failed}
      else
        File.write!(Path.join(cwd, "original.txt"), "updated\r\n")
        {:ok, evidence}
      end
    end

    assert {:error, :project_check_failed} =
             module.integrate(state, [artifact], checks, fn -> :ok end)

    assert File.read!(Path.join(ctx.root, "original.txt")) == original
    assert Bitwise.band(File.stat!(Path.join(ctx.root, "original.txt")).mode, 0o777) == 0o600
  end

  test "parent cancellation interrupts integration and its guardian restores accepted paths",
       ctx do
    observer = self()
    {module, state} = ctx.workspace

    workspace =
      {module, %{state | journal: {ObservingJournal, %{journal: state.journal, owner: observer}}}}

    ctx = %{ctx | workspace: workspace}

    checks = fn cwd ->
      if cwd == ctx.root do
        send(observer, {:checking_primary, self()})

        receive do
          :finish -> :ok
        end
      else
        send(observer, :checking_candidate)
      end

      {:ok, %{"status" => "passed", "check" => "held check"}}
    end

    {group, result} = ready(ctx, checks: checks)
    waiter = Task.async(fn -> Writers.integrate(group, digests(result), :owner) end)
    assert_receive :checking_candidate
    assert_receive {:transaction, key, "prepared"}
    assert_receive {:checking_primary, _worker}
    assert :ok = Session.cancel(ctx.parent)
    assert {:error, :cancelled} = Task.await(waiter)
    assert_receive {:transaction, ^key, "rolled_back"}
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert File.read!(Path.join(ctx.root, "unrelated.txt")) == "keep my work\n"
    assert :ok = Writers.close(group, :owner)
  end

  test "killing the integration task leaves the guardian able to restore primary files", ctx do
    observer = self()
    {module, state} = ctx.workspace
    journal = {ObservingJournal, %{journal: state.journal, owner: observer}}
    ctx = %{ctx | workspace: {module, %{state | journal: journal}}}

    checks = fn cwd ->
      if cwd == ctx.root do
        send(observer, {:checking_primary, self()})
        receive do: (:finish -> :ok)
      else
        send(observer, :checking_candidate)
      end

      {:ok, %{"status" => "passed", "check" => "held check"}}
    end

    {group, result} = ready(ctx, checks: checks)
    waiter = Task.async(fn -> Writers.integrate(group, digests(result), :owner) end)
    assert_receive :checking_candidate
    assert_receive {:transaction, key, "prepared"}
    assert_receive {:checking_primary, worker}
    Process.exit(worker, :kill)
    assert {:error, {:integration_interrupted, :killed}} = Task.await(waiter, :infinity)
    assert_receive {:transaction, ^key, "rolled_back"}
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert File.read!(Path.join(ctx.root, "unrelated.txt")) == "keep my work\n"
    assert Session.info(ctx.parent).status == :idle
    assert :ok = Writers.close(group, :owner)
  end

  test "a foreign edit during failed checks stays blocked rather than being overwritten", ctx do
    checks = fn cwd ->
      if cwd == ctx.root do
        File.write!(Path.join(cwd, "one.txt"), "concurrent user edit")
        {:error, :failed}
      else
        {:ok, %{"status" => "passed", "check" => "candidate"}}
      end
    end

    {group, result} = ready(ctx, checks: checks)

    assert {:error, {:integration_unresolved, key, {:error, :failed}, {:error, :foreign_changes}}} =
             Writers.integrate(group, digests(result), :owner)

    assert File.read!(Path.join(ctx.root, "one.txt")) == "concurrent user edit"

    assert {:error, {:unresolved_integration, ^key}} =
             Writers.integrate(group, digests(result), :owner)

    assert {:error, :foreign_changes} = Worktree.recover(ctx.workspace, key)
    assert :ok = Writers.close(group, :owner)
  end

  defp kill_runtime(root, directory, phase) do
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    arguments =
      ["--erl", "+S 2:2"] ++
        paths ++ ["test/fixtures/writer_runtime_loss.ex", root, directory, phase]

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 4096},
        args: arguments
      ])

    on_exit(fn -> if Port.info(port), do: Port.close(port) end)
    assert_receive {^port, {:data, {:eol, "runtime ready"}}}
    assert_receive {^port, {:data, {:eol, "artifact ready"}}}
    assert_receive {^port, {:data, {:eol, bytes}}}
    %{"transaction_id" => key, "os_pid" => os_pid} = JSON.decode!(String.trim(bytes))
    assert {_output, 0} = System.cmd("kill", ["-KILL", os_pid], stderr_to_stdout: true)
    assert_receive {^port, {:exit_status, status}}
    assert status != 0
    key
  end
end
