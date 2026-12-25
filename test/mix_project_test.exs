defmodule Lemieux.MixProjectTest do
  use ExUnit.Case, async: true

  # These inputs are read at runtime, outside Mix's module dependency graph.
  @external_resource ".formatter.exs"
  @external_resource ".github/workflows/ci.yml"
  @external_resource "VERSION"
  @external_resource "mix.exs"
  @external_resource "scripts/check_lock_drift.exs"
  @external_resource "scripts/test_shards.py"

  @moduletag :tmp_dir

  test "the package version matches the standalone release version" do
    assert Mix.Project.config()[:version] == "VERSION" |> File.read!() |> String.trim()
  end

  test "the dependency manifest can be evaluated in isolation", %{tmp_dir: tmp_dir} do
    File.cp!("mix.exs", Path.join(tmp_dir, "mix.exs"))

    {output, status} =
      System.cmd("mix", ["help"],
        cd: tmp_dir,
        env: [{"MIX_ENV", "dev"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end

  test "the root formatter owns consumer sources but never its fetched formatters", %{
    tmp_dir: dir
  } do
    File.cp!(".formatter.exs", Path.join(dir, ".formatter.exs"))
    consumer = Path.join(dir, "test/package_consumer")
    source = Path.join(consumer, "lib/example.ex")
    File.mkdir_p!(Path.dirname(source))
    File.write!(source, "defmodule Consumer,do: :ok\n")

    generated =
      for path <- ["deps/fixture/.formatter.exs", "_build/test/lib/fixture/generated.ex"] do
        file = Path.join(consumer, path)
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, "[:untouched,   :generated]\n")
        file
      end

    {output, status} = System.cmd("mix", ["format"], cd: dir, stderr_to_stdout: true)
    assert status == 0, output
    assert File.read!(source) == "defmodule Consumer, do: :ok\n"
    for file <- generated, do: assert(File.read!(file) == "[:untouched,   :generated]\n")
  end

  test "the extended gate measures after building the nested Mix projects" do
    aliases = Mix.Project.config()[:aliases]
    full = aliases[:"precommit.full"]
    assert aliases[:precommit] -- full == []

    if Version.match?(System.version(), "~> 1.20") do
      before_quality = Enum.take_while(full, &(&1 != "cmd mix quality"))
      assert "cmd scripts/check_package.sh" in before_quality

      assert Enum.any?(
               before_quality,
               &String.starts_with?(&1, "cmd python3 scripts/check_examples.py ")
             )
    end
  end

  test "local gates enforce the same coverage check as CI in a separate VM" do
    aliases = Mix.Project.config()[:aliases]

    quality? = Version.match?(System.version(), "~> 1.20")
    check = if quality?, do: "cmd mix quality", else: "cmd mix test.cover"

    for gate <- [:precommit, :"precommit.full", :ci] do
      commands = aliases[gate]
      assert Enum.count(commands, &(&1 == "test --warnings-as-errors --raise")) == 1
      assert Enum.filter(commands, &(&1 in ["cmd mix quality", "cmd mix test.cover"])) == [check]

      for command <- ["dialyzer", "credo --strict", "deps.unlock --check-unused"] do
        assert command in commands == not quality?
      end

      assert "format" in commands == (gate != :ci)
      assert "format --check-formatted" in commands == (gate == :ci and not quality?)

      host = for "cmd --cd dist/lmx " <> command <- commands, do: command

      assert Enum.filter(host, &String.ends_with?(&1, " --warnings-as-errors")) == [
               "env MIX_ENV=test mix compile --warnings-as-errors",
               "env MIX_ENV=test mix test --warnings-as-errors"
             ]
    end

    assert ["plumbline.ci", verify] = aliases[:quality]
    assert is_function(verify, 1)
    assert Lemieux.MixProject.cli()[:preferred_envs][:quality] == :test
    assert Code.ensure_loaded?(Plumbline) == quality?

    assert aliases[:"test.cover"] ==
             "test --cover --preload-modules --warnings-as-errors --raise --max-cases 1"

    refute aliases[:"test.fast"] =~ "max-cases"

    assert Lemieux.MixProject.cli()[:preferred_envs][:"test.cover"] == :test

    assert File.read!("scripts/test_shards.py") =~ ~s("test.cover" if args.mode == "coverage")
    assert File.read!(".github/workflows/ci.yml") =~ "run: mix test.coverage"
  end

  if Version.match?(System.version(), "~> 1.20") do
    @quality_script "scripts/quality.exs"
    @external_resource @quality_script
    Code.require_file(@quality_script)

    test "only a complete protected measurement can supply CI results", %{tmp_dir: dir} do
      plan = Plumbline.Plan.current()
      checks = Map.new(Plumbline.Plan.executions(plan), &{&1.id, %{exit_code: 0}})
      policy = Plumbline.Lock.policy(plan, :type_checked)

      report = %{
        measured: :type_checked,
        protected: :type_checked,
        state: :measured,
        plan: plan,
        observations: checks,
        coverage: 91.4,
        floor: 90,
        lock: %{policy: policy},
        api: %{status: :protected},
        behavior: %{status: :protected},
        failures: [],
        advisories: []
      }

      output = Path.join(dir, "step-output")

      for change <- [
            %{measured: :documented},
            %{protected: nil},
            %{state: :stale},
            %{floor: 89},
            %{coverage: nil},
            %{coverage: 89.99},
            %{observations: Map.put(checks, "dialyzer", %{exit_code: 1})},
            %{api: %{status: :changed}},
            %{behavior: %{status: :unprotected}},
            %{observations: Map.delete(checks, "reach.check")},
            %{lock: %{policy: Map.delete(policy, "check obligations")}},
            %{advisories: ["doctor"]},
            %{failures: ["api"]}
          ] do
        assert_raise Mix.Error, fn ->
          Lemieux.Quality.verify!(Map.merge(report, change), output)
        end

        refute File.exists?(output)
      end

      assert :ok = Lemieux.Quality.verify!(report, output)
      assert File.read!(output) == "coverage=91.4\nfloor=90\ndialyzer=0\n"
    end
  end

  test "a coverage failure stops the gate even when every test passes", %{tmp_dir: tmp_dir} do
    coverage_check = Mix.Project.config()[:aliases][:"test.cover"]
    assert is_binary(coverage_check)
    File.mkdir_p!(Path.join(tmp_dir, "lib"))
    File.mkdir_p!(Path.join(tmp_dir, "test"))

    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule CoverageGateFixture.MixProject do
      use Mix.Project
      def project do
        [app: :coverage_gate_fixture, version: "0.1.0", deps: [],
         test_coverage: [summary: [threshold: 85]],
         aliases: [gate: ["cmd mix test.cover", &after_coverage/1],
                   "test.cover": #{inspect(coverage_check)}]]
      end
      def cli, do: [preferred_envs: [gate: :test, "test.cover": :test]]
      defp after_coverage(_args), do: File.write!("after-coverage", "ran")
    end
    """)

    File.write!(Path.join(tmp_dir, "lib/fixture.ex"), """
    defmodule CoverageGateFixture do
      def covered, do: :ok
      def uncovered, do: :never_called
    end
    """)

    File.write!(Path.join(tmp_dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(tmp_dir, "test/fixture_test.exs"), """
    defmodule CoverageGateFixtureTest do
      use ExUnit.Case, async: true
      test "passes" do
        assert CoverageGateFixture.covered() == :ok
        File.write!("test-passed", "ran")
      end
    end
    """)

    {output, status} =
      System.cmd("mix", ["gate"], cd: tmp_dir, stderr_to_stdout: true)

    assert status != 0, output
    assert File.exists?(Path.join(tmp_dir, "test-passed")), output
    assert output =~ "Coverage test failed"
    refute File.exists?(Path.join(tmp_dir, "after-coverage"))
  end

  describe "scripts/check_lock_drift.exs" do
    test "fails naming each shared dependency the two locks resolve differently", %{
      tmp_dir: tmp_dir
    } do
      root =
        write_lock(tmp_dir, "root.lock", [
          hex("jsv", "0.23.1"),
          hex("texture", "2.0.0"),
          hex("req", "0.7.1"),
          hex("only_here", "1.0.0")
        ])

      release = write_lock(tmp_dir, "release.lock", [hex("jsv", "0.21.2"), hex("req", "0.7.1")])

      {output, status} = drift_check([root, release])

      assert status == 1, output
      assert output =~ ~r/jsv\b.*0\.23\.1.*0\.21\.2/
      # A checkout path printed in a drift line can itself contain "req".
      refute output =~ ~r/^  (req|only_here):/m
    end

    test "passes when every shared dependency resolves identically", %{tmp_dir: tmp_dir} do
      root = write_lock(tmp_dir, "root.lock", [hex("jsv", "0.23.1"), hex("only_here", "1.0.0")])

      release =
        write_lock(tmp_dir, "release.lock", [hex("jsv", "0.23.1"), hex("castle", "0.3.1")])

      assert {_output, 0} = drift_check([root, release])
    end

    test "tolerates only the reviewed exceptions it is given", %{tmp_dir: tmp_dir} do
      root = write_lock(tmp_dir, "root.lock", [hex("jsv", "0.23.1"), hex("req", "0.7.2")])
      release = write_lock(tmp_dir, "release.lock", [hex("jsv", "0.21.2"), hex("req", "0.7.1")])

      {output, 1} = drift_check(["--allow", "jsv", root, release])
      [notices, failures] = String.split(output, "Lockfiles disagree", parts: 2)
      assert notices =~ "Allowed drift: jsv:"
      assert failures =~ "req:"
      refute failures =~ "jsv:"

      assert {_output, 0} = drift_check(["--allow", "jsv,req", root, release])
    end

    test "says when a reviewed exception no longer drifts", %{tmp_dir: tmp_dir} do
      root = write_lock(tmp_dir, "root.lock", [hex("jsv", "0.23.1")])
      release = write_lock(tmp_dir, "release.lock", [hex("jsv", "0.23.1")])

      {output, 0} = drift_check(["--allow", "jsv", root, release])
      assert output =~ ~r/jsv.*no longer drifts/
    end
  end

  defp drift_check(args),
    do: System.cmd("elixir", ["scripts/check_lock_drift.exs" | args], stderr_to_stdout: true)

  defp hex(name, version),
    do: ~s(  "#{name}": {:hex, :#{name}, "#{version}", "0000", [:mix], [], "hexpm", "1111"},)

  defp write_lock(dir, name, entries) do
    path = Path.join(dir, name)
    File.write!(path, Enum.join(["%{" | entries] ++ ["}"], "\n"))
    path
  end
end
