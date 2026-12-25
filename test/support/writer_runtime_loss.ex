# This fixture blocks at durable transaction boundaries so its entire BEAM can
# be killed. A process-only kill leaves guardians alive and cannot prove cold
# recovery from file images and a stale OS-owner lock.
defmodule LemieuxTest.WriterRuntimeLoss do
  @moduledoc false
  @behaviour Lemieux.Jobs.Journal
  alias Lemieux.Jobs.Journal
  alias Lemieux.Writers.{Plan, Worktree}

  def read(state, key), do: Journal.read(state.inner, key)
  def scan(state, prefix, cursor, limit), do: Journal.scan(state.inner, prefix, cursor, limit)
  def lock(state, key), do: Journal.lock(state.inner, key)
  def unlock(state, key, lock), do: Journal.unlock(state.inner, key, lock)

  def write(state, key, revision, value) do
    if state.phase == "rollback" and value["status"] == "rolled_back", do: pause(state.owner, key)
    outcome = Journal.write(state.inner, key, revision, value)

    if String.starts_with?(key, "transaction-") and value["status"] == state.phase and
         match?({:ok, _}, outcome),
       do: pause(state.owner, key)

    outcome
  end

  defp pause(owner, key) do
    send(owner, {:paused, self(), key})

    Process.sleep(:timer.minutes(1))
    exit(:runtime_not_killed)
  end

  @spec run(root :: Path.t(), directory :: Path.t(), phase :: String.t()) ::
          {String.t(), String.t()}
  def run(root, directory, phase) do
    owner = self()

    {pid, ref} =
      spawn_monitor(fn ->
        outcome = integrate(owner, root, directory, phase)
        send(owner, {:returned, self(), outcome})
      end)

    receive do
      {:paused, ^pid, key} ->
        {key, System.pid()}

      {:returned, ^pid, outcome} ->
        raise "writer returned before #{phase}: #{inspect(outcome)}"

      {:DOWN, ^ref, :process, ^pid, reason} ->
        raise "writer exited before #{phase}: #{inspect(reason)}"
    end
  end

  defp integrate(owner, root, directory, phase) do
    {:ok, _} = Application.ensure_all_started(:crypto)
    {module, state} = Worktree.new(root: root, directory: directory)

    plan =
      Plan.new(
        id: "cold",
        task: "Update files",
        paths: ["original.txt", "one.txt"],
        tools: ["write"]
      )

    {:ok, isolated} = module.prepare(state, "cold", plan)
    File.write!(Path.join(isolated.cwd, "original.txt"), "updated\n")
    File.write!(Path.join(isolated.cwd, "one.txt"), "one\n")
    report = %{"summary" => "fixture", "critical_findings" => [], "uncertainties" => []}
    evidence = %{"status" => "passed", "check" => "fixture"}
    result = %{session_id: "cold-fixture", entries: [], report: report}
    {:ok, artifact} = module.export(state, isolated, plan, result, evidence)
    :ok = module.release(state, isolated)
    journal = {__MODULE__, %{inner: state.journal, phase: phase, owner: owner}}
    state = %{state | journal: journal}

    checks = fn cwd ->
      if phase == "applied" and cwd == root do
        {:ok, [record]} = Journal.scan(state.journal, "transaction-", nil, 100)
        pause(owner, record.key)
      end

      if phase == "rollback" and cwd == root,
        do: {:error, :rollback_fixture},
        else: {:ok, evidence}
    end

    module.integrate(state, [artifact], checks, fn -> :ok end)
  end
end
