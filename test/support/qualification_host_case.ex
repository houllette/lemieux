defmodule LemieuxTest.QualificationHostCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  alias Lemieux.CLI.Learning.Fixtures
  alias Lemieux.Environment.Local
  alias Lemieux.Providers.Scripted

  using do
    quote do
      import LemieuxTest.QualificationHostCase,
        only: [
          context: 2,
          context: 4,
          task_provider: 0,
          usage: 0,
          evidence: 2,
          evidence: 3,
          abstain: 1,
          session_id: 1
        ]

      @moduletag :tmp_dir
    end
  end

  # No arbitrary shell or hosted provider in this integration test. The hidden
  # grader gets deterministic output only when the scripted edit was installed.
  defmodule Confined do
    @moduledoc false
    @behaviour Lemieux.Environment
    @impl true
    def read_file(_, cwd, path), do: Local.read_file(nil, cwd, path)
    @impl true
    def stream_file(_, cwd, path), do: Local.stream_file(nil, cwd, path)
    @impl true
    def write_file(_, cwd, path, bytes), do: Local.write_file(nil, cwd, path, bytes)
    @impl true
    def run(cases, command, opts) do
      fixed = File.read!(Path.join(opts[:cwd], "solution.py")) == "fixed"

      if String.starts_with?(command, "python main.py ") do
        output = if fixed, do: Enum.map(cases, &elem(&1, 1)), else: []
        {:ok, [{:data, JSON.encode!(output)}, {:exit_status, 0}]}
      else
        {:ok,
         [
           {:data, if(fixed, do: "checks passed", else: "AssertionError")},
           {:exit_status, if(fixed, do: 0, else: 1)}
         ]}
      end
    end
  end

  setup %{tmp_dir: dir} do
    [fixture | _] = Fixtures.materialize(Path.join(dir, "source"), 1)
    supervisor = :"qualification_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: supervisor})
    root = Path.join(dir, "run")
    File.mkdir_p!(root)

    config = %{
      root: root,
      enabled: true,
      model: "test:model",
      effort: "default",
      # Preparing a disk-backed episode can exceed five seconds on CI. These
      # fixtures exercise learning/accounting; resource timeout behavior has
      # its own tests and must not decide an ordinary episode's outcome here.
      acquisition_timeout_ms: 60_000,
      # Exercise capture evidence through real disk storage without depending
      # on the production deadline under a concurrent suite. The capture
      # extension tests exercise expiration and worker cleanup directly.
      capture_timeout_ms: 2_000,
      supervisor: supervisor,
      scope: %{"id" => "qualification/test"},
      environment: {Confined, fixture.cases},
      isolated: true,
      initial_lessons: [],
      fixtures: %{fixture.id => fixture}
    }

    %{config: config, fixture: fixture}
  end

  @spec context(map(), String.t(), [String.t()], [String.t()]) :: map()
  def context(fixture, arm, ids \\ [], cases \\ []) do
    %{
      "arm" => arm,
      "repetition" => 1,
      "task" => %{"id" => fixture.id, "source_sha256" => fixture.source_sha256},
      "allowance" => %{
        "requests" => 160,
        "tokens" => 3_000_000,
        "time_ms" => 2_000_000,
        "cost_usd" => nil
      },
      "prior_lesson_ids" => ids,
      "available_case_ids" => cases
    }
  end

  @spec evidence(config :: map(), ctx :: map(), arm :: String.t()) :: map()
  def evidence(config, ctx, arm \\ "updating") do
    Path.join(config.root, "1-#{ctx.fixture.id}-#{arm}/evidence.json")
    |> File.read!()
    |> JSON.decode!()
  end

  @spec session_id(observation :: map()) :: String.t()
  def session_id(%{"session_id" => id}) when is_binary(id) and id != "", do: id

  @spec abstain(reason :: String.t()) :: Scripted.turn()
  def abstain(reason) do
    manifest = %{"outcome" => "no_supported_improvement", "reason" => reason}

    Scripted.tool_call(
      "abstain",
      "write",
      %{"path" => "proposal/manifest.json", "content" => JSON.encode!(manifest)},
      usage: usage()
    )
  end

  @spec task_provider() :: Lemieux.Provider.t()
  def task_provider do
    Scripted.new([
      fn request ->
        if String.contains?(request.system, "harness proposer"),
          do: abstain("already passes"),
          else:
            Scripted.tool_call("check", "bash", %{"command" => "python checks.py"},
              usage: usage()
            )
      end,
      fn request ->
        if String.contains?(request.system, "harness proposer"),
          do: Scripted.complete("abstained", usage: usage()),
          else: Scripted.tool_call("read", "read", %{"path" => "solution.py"}, usage: usage())
      end,
      Scripted.tool_call("fix", "write", %{"path" => "solution.py", "content" => "fixed"},
        usage: usage()
      ),
      Scripted.tool_call("verify", "bash", %{"command" => "python checks.py"}, usage: usage()),
      Scripted.complete("done", usage: usage())
    ])
  end

  @spec usage() :: map()
  def usage, do: %{"input_tokens" => 2, "output_tokens" => 2}
end
