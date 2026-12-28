defmodule RepositoryRulesTest do
  use ExUnit.Case, async: true

  # Make workflow-only edits visible to mix test --stale.
  @external_resource ".github/rulesets/main.json"
  @external_resource ".github/rulesets/releases.json"
  @external_resource ".github/actions/setup/action.yml"
  @external_resource ".github/workflows/eval.yml"
  @external_resource ".github/workflows/ci.yml"
  @external_resource ".github/workflows/public-readiness.yml"
  @external_resource ".github/workflows/release.yml"

  @observations %{"ci" => ~w(observe-source-reuse)}

  test "the protected branch requires the terminal gates for CI and public readiness" do
    policy = read_json(".github/rulesets/main.json")
    rule = Enum.find(policy["rules"], &(&1["type"] == "required_status_checks"))
    checks = rule["parameters"]["required_status_checks"]

    expected =
      for file <- ~w(ci public-readiness),
          job <- required_jobs(file),
          name <- names(job),
          do: name

    assert Enum.sort(Enum.map(checks, & &1["context"])) == Enum.sort(expected)
    assert Enum.all?(checks, &(&1["integration_id"] == 15_368))
    assert rule["parameters"]["strict_required_status_checks_policy"]
    assert policy["enforcement"] == "active"
    assert policy["bypass_actors"] == []
    assert policy["conditions"]["ref_name"]["include"] == ["refs/heads/main"]
  end

  test "Lint & test requires a successful Plumbline run with the approved base lock" do
    jobs = workflow("ci")["jobs"]
    assert "plumbline" in jobs["test"]["needs"]

    assert Enum.any?(jobs["test"]["steps"], fn step ->
             (step["run"] || "") =~ ~s(test "${{ needs.plumbline.result }}" = success)
           end)

    job = Map.fetch!(jobs, "plumbline")
    refute job["if"]
    assert Enum.any?(job["steps"], &String.contains?(&1["run"] || "", "PLUMBLINE_BASE_LOCK"))
  end

  test "native browser tests gate the build on both local engines" do
    jobs = workflow("ci")["jobs"]
    assert "browser" in jobs["test"]["needs"]
    job = jobs["browser"]
    refute job["if"]
    script = Enum.map_join(job["steps"], "\n", &(&1["run"] || ""))
    assert script =~ "mix lmx browser install blood"
    assert script =~ "for engine in blood chromium"
    assert script =~ "--include browser test/lemieux/extensions/browser/native_test.exs"
    refute script =~ "--no-sandbox"
  end

  test "the required coverage and Dialyzer checks consume one Plumbline measurement" do
    jobs = workflow("ci")["jobs"]

    # Count task invocations across all steps, including the local aliases
    # that run the whole gate. The other direct runs exercise a specific
    # environment or the standalone host. test.coverage only joins exports.
    tasks = ~w(ci precommit precommit.full quality plumbline.ci dialyzer
               test test.fast test.full test.cover test.distributed)

    runs =
      for {id, job} <- jobs,
          %{"run" => script} <- job["steps"],
          [_, task] <- Regex.scan(~r/\bmix\s+([\w.]+)/, script),
          task in tasks,
          do: {id, task}

    assert Enum.sort(runs) == [
             {"browser", "test"},
             {"distributed", "test.distributed"},
             {"learning-replay", "test"},
             {"plumbline", "quality"},
             {"release-host", "test"},
             {"sandbox", "test"}
           ]

    measurement = jobs["plumbline"]
    assert Enum.any?(measurement["steps"], &(&1["with"]["name"] == "coverage-report"))
    quality = Enum.find(measurement["steps"], &(&1["id"] == "quality"))
    assert quality["run"] =~ ~s(LEMIEUX_QUALITY_OUTPUT="$GITHUB_OUTPUT" mix quality)
    assert quality["run"] =~ ~s(test_shards.py inventory "$history" cover/cases.json)

    for output <- ~w(coverage floor dialyzer) do
      assert measurement["outputs"][output] == "${{ steps.quality.outputs.#{output} }}"
    end

    for {id, variable} <- [{"coverage", "MEASURED"}, {"dialyzer", "EXIT_CODE"}] do
      job = Map.fetch!(jobs, id)
      assert "plumbline" in List.wrap(job["needs"])
      assert job["if"] =~ "!cancelled()"
      assert [step] = job["steps"]

      assert step["env"]["QUALITY"] == "${{ needs.plumbline.result }}"
      assert step["env"][variable] == "${{ needs.plumbline.outputs.#{id} }}"
    end

    # Keep a cold, same-seed comparison available without paying for a
    # second instrumented suite on every push.
    trigger = jobs["ordinary-serial"]["if"]
    assert trigger =~ "serial_comparison"

    shards =
      for {id, job} <- jobs,
          %{"uses" => "./.github/actions/test-shard", "with" => %{"mode" => mode}} <-
            job["steps"],
          do: {id, mode, job["if"]}

    assert Enum.sort(shards) == [
             {"coverage-serial", "coverage", trigger},
             {"coverage-shards", "coverage", trigger},
             {"floor-shards", "ordinary", nil},
             {"ordinary", "ordinary", nil},
             {"ordinary-serial", "ordinary", trigger}
           ]

    assert jobs["coverage-serial"]["env"]["LEMIEUX_COLD_PORTABLE_CONSUMER"] == "1"
    assert hd(jobs["coverage"]["steps"])["env"]["COMPARE"] == trigger
    assert "coverage-comparison" in jobs["coverage"]["needs"]
    assert Enum.sort(jobs["coverage-comparison"]["needs"]) == ~w(coverage-serial coverage-shards)
  end

  test "one compiler populates the shared test build and releases never restore it" do
    {:ok, setup} = YamlElixir.read_from_file(".github/actions/setup/action.yml")
    defaults = Map.new(setup["inputs"], fn {key, input} -> {key, input["default"]} end)

    users =
      for name <- ~w(ci public-readiness eval release),
          {id, job} <- workflow(name)["jobs"],
          %{"uses" => "./.github/actions/setup"} = step <- job["steps"],
          inputs = Map.merge(defaults, step["with"] || %{}),
          inputs["project"] == ".",
          inputs["cache-mode"] != "off",
          into: %{} do
        {{name, id}, {inputs["cache-key"], inputs["cache-mode"]}}
      end

    assert {group, "save"} = users[{"ci", "static"}]
    assert [{"ci", "static"}] == for({job, {^group, "save"}} <- users, do: job)

    for id <- ~w(ordinary plumbline learning-replay security coverage-shards) do
      assert users[{"ci", id}] == {group, "restore"}
    end

    refute Enum.any?(users, fn {{name, _id}, _cache} -> name == "release" end)
  end

  test "sole-maintainer merges still require a pull request and resolved conversations" do
    rules = read_json(".github/rulesets/main.json")["rules"]
    pull = Enum.find(rules, &(&1["type"] == "pull_request"))["parameters"]

    assert pull["required_approving_review_count"] == 0
    assert pull["required_review_thread_resolution"]
    assert pull["allowed_merge_methods"] == ["squash"]

    assert Enum.all?(~w(deletion non_fast_forward required_linear_history), fn type ->
             Enum.any?(rules, &(&1["type"] == type))
           end)
  end

  test "version tags allow creation but cannot be moved or deleted through a bypass" do
    policy = read_json(".github/rulesets/releases.json")
    assert policy["target"] == "tag"
    assert policy["enforcement"] == "active"
    assert policy["bypass_actors"] == []
    assert policy["conditions"]["ref_name"]["include"] == ["refs/tags/v*"]

    assert Enum.sort(Enum.map(policy["rules"], & &1["type"])) ==
             ~w(deletion non_fast_forward update)
  end

  test "promoted tags reach attestation and the draft only after their direct prerequisites pass" do
    jobs = workflow("release")["jobs"]

    for {id, prerequisites} <- [{"attest", ~w(assemble)}, {"draft", ~w(assemble attest)}] do
      job = Map.fetch!(jobs, id)
      assert List.wrap(job["needs"]) == prerequisites

      # An implicit success() also considers the build jobs skipped by promotion.
      assert job["if"] =~ "!cancelled()"
      assert job["if"] =~ "github.event_name == 'push'"
      assert job["if"] =~ "startsWith(github.ref, 'refs/tags/v')"

      for name <- prerequisites do
        assert job["if"] =~ "needs.#{name}.result == 'success'"
      end
    end
  end

  defp read_json(path), do: path |> File.read!() |> JSON.decode!()

  defp workflow(name) do
    {:ok, data} = YamlElixir.read_from_string(File.read!(".github/workflows/#{name}.yml"))
    data
  end

  # A required aggregator owns its prerequisite lanes. Observation-only jobs
  # may consume the results but never replace the required contexts.
  defp required_jobs(file) do
    jobs = file |> workflow() |> Map.fetch!("jobs") |> Map.drop(Map.get(@observations, file, []))
    prerequisites = for {_id, job} <- jobs, dependency <- List.wrap(job["needs"]), do: dependency
    jobs |> Map.drop(prerequisites) |> Map.values()
  end

  defp names(%{"name" => name, "strategy" => %{"matrix" => %{"include" => rows}}}) do
    Enum.map(rows, fn row ->
      Regex.replace(~r/\$\{\{ matrix\.(\w+) \}\}/, name, fn _, key -> Map.fetch!(row, key) end)
    end)
  end

  defp names(%{"name" => name}), do: [name]
end
