defmodule Lemieux.ExtensionConfirmationTest do
  # Fresh consumers timed out before grading when these builds overlapped
  # portable package compilation and host fingerprinting. Run the three
  # workloads in sequence so each still exercises its own time limits.
  use ExUnit.Case, async: true, group: :learning_runtime

  alias Lemieux.Benchmark.Corpus
  alias Lemieux.Benchmark.Manifest
  alias Lemieux.Contract
  alias Lemieux.Experiment.CodeGate
  alias Lemieux.Experiment.Plan
  alias Lemieux.Learning.Extension.Build
  alias Lemieux.Learning.Extension.Confirmation
  alias Lemieux.Learning.Extension.Confirmation.Evidence
  alias Lemieux.Learning.Extension.Export
  alias Lemieux.Learning.Extension.Tree
  alias LemieuxTest.Paths

  @moduletag :tmp_dir
  @consumer_timeout_ms :timer.minutes(1)

  setup_all do
    %{runtime: LemieuxTest.FrozenRuntime.create()}
  end

  setup :freeze_defaults

  # The typed case freezes its own pair with the real procedure loader.
  defp freeze_defaults(%{typed_procedure: true}), do: :ok

  defp freeze_defaults(%{tmp_dir: root, runtime: runtime}) do
    source = Path.join(root, "source")
    File.mkdir_p!(Path.join(source, "lib"))

    File.write!(Path.join(source, "mix.exs"), """
    defmodule ConfirmationFixture.MixProject do
      use Mix.Project
      def project, do: [app: :confirmation_fixture, version: "0.1.0"]
    end
    """)

    File.write!(Path.join(source, "lib/fixture.ex"), """
    defmodule ConfirmationFixture do
      def configure(profile), do: {:ok, [answer: profile["options"]["answer"]], profile}
      def run(input, opts) do
        true = Enum.sort(Map.keys(input)) == [:cwd, :prompt, :timeout_ms]
        {:ok, %{"status" => "completed", "answer" => opts[:answer]}}
      end
    end
    """)

    File.write!(
      Path.join(source, "lemieux-extension.json"),
      JSON.encode!(%{
        "schema_version" => 1,
        "module" => "ConfirmationFixture",
        "files" => ["mix.exs", "lib/fixture.ex"],
        "dependencies" => %{"mix.exs" => [], "lib/fixture.ex" => []},
        "capabilities" => []
      })
    )

    profile = %{
      "execution" => "scripted",
      "model" => "none",
      "tools" => [],
      "options" => %{"answer" => "no"}
    }

    {:ok, control} =
      Build.freeze(source, Path.join(root, "control"), profile, runtime_paths: runtime)

    {:ok, candidate} =
      Build.freeze(
        source,
        Path.join(root, "candidate"),
        put_in(profile, ["options", "answer"], "yes"),
        runtime_paths: runtime
      )

    %{control: control, candidate: candidate}
  end

  setup %{tmp_dir: root} do
    evaluator = Paths.new_directory!(root, "evaluator")
    File.write!(Path.join(evaluator, "grade"), "#!/bin/sh\n[ \"$1\" = yes ]\n")
    File.chmod!(Path.join(evaluator, "grade"), 0o755)

    tasks =
      Enum.map(~w(dev fresh-a fresh-b), fn id ->
        cwd = Paths.new_directory!(root, id)
        File.write!(Path.join(cwd, "input.txt"), id)

        %{
          "id" => id,
          "prompt" => "answer",
          "cwd" => cwd,
          "timeout_ms" => 10_000,
          "metadata" => %{"cluster_id" => id},
          "grader" => %{"command" => ["grade", "{answer}"]}
        }
      end)

    {:ok, manifest} = Manifest.from_map(%{"version" => 1, "tasks" => tasks}, root)

    {:ok, corpus} =
      Corpus.new(manifest, %{"dev" => :development, "fresh-a" => :holdout, "fresh-b" => :holdout})

    attrs = %{
      "hypothesis" => "fixture candidate passes more independent clusters",
      "metric" => %{"kind" => "continuous", "minimum_effect" => 0.1},
      "stopping_rule" => %{"minimum_pairs" => 2, "confidence" => 0.95},
      "budget" => %{"maximum_cost_usd" => 10},
      "extension_policy" => %{
        "repetitions" => 1,
        "maximum_cost_usd" => 10,
        "max_cost_per_attempt_usd" => 0.1,
        "maximum_mean_latency_ms" => 10_000,
        "unknown_cost" => "allow"
      }
    }

    %{corpus: corpus, attrs: attrs, evaluator: evaluator}
  end

  defp export_review(candidate) do
    assert {:ok, inventory} =
             Tree.read(Path.join(candidate.root, "source/lemieux-extension-export.json"))

    digest = Contract.digest(inventory["files"])

    gate = %{
      "content_sha256" => digest,
      "evidence" =>
        Map.new(
          CodeGate.required_evidence(),
          &{&1, %{"passed" => true, "digest" => Contract.sha256("fixture-" <> &1)}}
        )
    }

    review = %{
      "actor" => "fixture-reviewer",
      "content_sha256" => digest,
      "decision" => "approved_for_export"
    }

    {gate, review}
  end

  test "confirmed export binds the tested source and excludes all hidden material", context do
    assert {:ok, confirmation} = prepare(context)
    assert Bitwise.band(File.stat!(confirmation.root).mode, 0o777) == 0o700

    assert {:ok, %{"verdict" => "pass", "resources" => %{"cost_usd" => nil}}} =
             Confirmation.run(confirmation)

    assert {:ok, exposure} = Confirmation.exposure(confirmation)
    assert exposure.source_case_ids == ~w(fresh-a fresh-b)
    assert {:error, :eexist} = Confirmation.run(confirmation)
    destination = Path.join(context.tmp_dir, "installed")

    assert {:error, :executable_export_requires_bound_gate_and_human_review} =
             Confirmation.export(confirmation, destination)

    {gate, review} = export_review(context.candidate)

    assert {:error, _} =
             Confirmation.export(confirmation, destination,
               code_gate: gate,
               review: Map.put(review, "content_sha256", "wrong")
             )

    assert {:error, _} =
             Confirmation.export(confirmation, destination,
               code_gate: put_in(gate, ["evidence", "precommit", "passed"], false),
               review: review
             )

    assert {:ok, receipt} =
             Confirmation.export(confirmation, destination, code_gate: gate, review: review)

    assert receipt["qualification"] == "confirmed"
    assert receipt["build_sha256"] == context.candidate.sha256
    assert receipt["production_active"] == false
    assert :ok = Export.verify(destination)
    assert :ok = Confirmation.verify_export(confirmation, destination, receipt)

    marker = Path.join(destination, "lemieux-extension-qualification.json")
    assert {:ok, ^receipt} = Tree.read(marker)

    caller = Map.put(receipt, "sha256", Contract.sha256("different receipt"))

    assert {:error, :confirmation_receipt_mismatch} =
             Confirmation.verify_export(confirmation, destination, caller)

    # The portable marker and the caller agree, but the retained run tested another build.
    other = receipt |> Map.delete("sha256") |> Map.put("build_sha256", context.control.sha256)
    other = Map.put(other, "sha256", Contract.digest(other))
    File.write!(marker, Contract.encode!(other))
    assert :ok = Export.verify(destination)

    assert {:error, :confirmation_receipt_mismatch} =
             Confirmation.verify_export(confirmation, destination, other)

    File.write!(marker, Contract.encode!(receipt))
    refute JSON.encode!(receipt) =~ "fresh-a"
    assert {:ok, files} = Tree.files(destination)
    refute Enum.any?(Map.keys(files), &String.contains?(&1, "evaluator"))

    # A real second Mix host compiles the exported extension as a path dependency.
    host = Paths.new_directory!(context.tmp_dir, "host")

    File.write!(Path.join(host, "mix.exs"), """
    defmodule ConfirmationHost.MixProject do
      use Mix.Project
      def project, do: [app: :confirmation_host, version: "0.1.0", deps: [{:confirmation_fixture, path: #{inspect(destination)}}]]
    end
    """)

    script = """
    profile = #{inspect(receipt["profile"])}
    {:ok, options, ^profile} = ConfirmationFixture.configure(profile)
    input = %{prompt: "smoke", cwd: File.cwd!(), timeout_ms: 1000}
    {:ok, result} = ConfirmationFixture.run(input, options)
    true = result["answer"] == "yes"
    {:ok, missed} = ConfirmationFixture.run(input, answer: "no")
    true = missed["answer"] == "no"
    IO.puts("confirmed-consumer-ok")
    """

    {output, status} =
      System.cmd("mix", ["run", "-e", script],
        cd: host,
        stderr_to_stdout: true,
        env: [
          {"MIX_ENV", "dev"},
          {"MIX_BUILD_PATH", Path.join(host, "_build")},
          {"MIX_DEPS_PATH", Path.join(host, "deps")}
        ]
      )

    assert status == 0, output
    assert output =~ "confirmed-consumer-ok"
  end

  @tag typed_procedure: true, timeout: :timer.minutes(3)
  test "a typed procedure survives confirmation, source export, fresh loading and exact rollback",
       context do
    {source, version, profile} = typed_source(context.tmp_dir)
    runtime = LemieuxTest.FrozenRuntime.session_paths()

    assert {:ok, control} =
             Build.freeze(source, Path.join(context.tmp_dir, "typed-control"), profile,
               runtime_paths: runtime
             )

    enabled = put_in(profile, ["options", "enabled"], true)

    assert {:ok, candidate} =
             Build.freeze(source, Path.join(context.tmp_dir, "typed-candidate"), enabled,
               runtime_paths: runtime
             )

    context = typed_corpus(Map.merge(context, %{control: control, candidate: candidate}))
    assert {:ok, confirmation} = prepare(context)
    assert {:ok, %{"verdict" => "pass"}} = Confirmation.run(confirmation)

    {gate, review} = export_review(candidate)

    package = Path.join(context.tmp_dir, "typed-export")

    assert {:ok, receipt} =
             Confirmation.export(confirmation, package, code_gate: gate, review: review)

    assert :ok = Confirmation.verify_export(confirmation, package, receipt)

    # Freeze the exported project again: execution must read its packaged asset
    # through the real skill loader, with no original in-memory version.
    assert {:ok, installed} =
             Build.freeze(package, Path.join(context.tmp_dir, "typed-installed"), enabled,
               runtime_paths: runtime
             )

    File.write!(
      Path.join(context.tmp_dir, "records.json"),
      JSON.encode!([" alpha ", "", " beta "])
    )

    input = %{prompt: "Normalize records", cwd: context.tmp_dir, timeout_ms: @consumer_timeout_ms}
    assert {:ok, result} = Build.run(installed, input)

    assert JSON.decode!(File.read!(Path.join(context.tmp_dir, "normalized.json"))) == [
             "alpha",
             "",
             "beta"
           ]

    assert [%{"id" => id, "sha256" => asset_digest}] = result["resolved_assets"]
    assert id == version.id
    assert asset_digest == version.digest
    assert result["rolled_back"] == true
    assert receipt["qualification"] == "confirmed"
    assert receipt["production_active"] == false
  end

  defp typed_source(root) do
    source = Path.join(root, "typed-source")
    template = Path.expand("examples/extensions/portable_procedure")

    for file <-
          ~w(mix.exs LICENSE lib/portable_procedure.ex lib/receiver.ex lemieux-extension.json) do
      target = Path.join(source, file)
      File.mkdir_p!(Path.dirname(target))
      File.cp!(Path.join(template, file), target)
    end

    File.mkdir!(Path.join(source, "priv"))

    attrs = %{
      "kind" => "skill",
      "payload" => %{"name" => "preserve-records"},
      "requires_tools" => ["write"],
      "triggers" => ["normalize records"],
      "files" =>
        Map.new(~w(SKILL.md references/rules.json), fn file ->
          {file, File.read!(Path.join([template, "procedure", file]))}
        end)
    }

    version = typed_asset_source(root, Path.join(source, "priv/learned"), attrs, template)

    profile = %{
      "execution" => "scripted",
      "model" => "test:portable-procedure",
      "tools" => ["read", "write"],
      "options" => %{"enabled" => false, "asset_sha256" => version.digest}
    }

    {source, version, profile}
  end

  defp typed_corpus(context) do
    tasks =
      Enum.map(context.corpus.manifest.tasks, fn task ->
        records =
          if task.id == "fresh-b", do: [" gamma ", "", " delta "], else: [" alpha ", "", " beta "]

        File.write!(Path.join(task.cwd, "records.json"), JSON.encode!(records))

        %{
          "id" => task.id,
          "cwd" => task.cwd,
          "prompt" => "Normalize records",
          "timeout_ms" => @consumer_timeout_ms,
          "metadata" => %{"cluster_id" => task.id},
          "grader" => %{"command" => ["grade", "{cwd}"]}
        }
      end)

    File.write!(Path.join(context.evaluator, "grade"), """
    #!/bin/sh
    exec python3 - "$1" <<'CHECK'
    import json, sys
    from pathlib import Path
    root = Path(sys.argv[1])
    expected = [s.strip() for s in json.loads((root / "records.json").read_text())]
    observed = json.loads((root / "normalized.json").read_text())
    raise SystemExit(0 if observed == expected else 1)
    CHECK
    """)

    {:ok, manifest} = Manifest.from_map(%{"version" => 1, "tasks" => tasks}, context.tmp_dir)

    {:ok, corpus} =
      Corpus.new(manifest, %{"dev" => :development, "fresh-a" => :holdout, "fresh-b" => :holdout})

    # The exported skill starts fresh VMs. Use the same allowance for
    # confirmation and installation. Test the latency rule on fixed rows.
    attrs =
      put_in(context.attrs, ["extension_policy", "maximum_mean_latency_ms"], @consumer_timeout_ms)

    %{context | corpus: corpus, attrs: attrs}
  end

  defp typed_asset_source(root, destination, attrs, template) do
    # Frozen consumers execute original disk BEAMs. Create the source with the
    # same validator, including under coverage, without weakening its binding.
    request = Paths.file!(root, "typed-asset-input.json", JSON.encode!(attrs))

    script = """
    [request, destination, owner] = System.argv()
    Code.require_file(owner)
    context = PortableProcedure.context()
    {:ok, version} = Lemieux.Learning.Asset.new(JSON.decode!(File.read!(request)), context)
    :ok = Lemieux.Learning.Asset.Source.write(version, destination, context)
    IO.write(JSON.encode!(%{"id" => version.id, "digest" => version.digest}))
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])
    owner = Path.join(template, "lib/portable_procedure.ex")

    {output, status} =
      System.cmd(
        "elixir",
        ["--erl", "+S 2:2"] ++ paths ++ ["-e", script, request, destination, owner],
        stderr_to_stdout: true
      )

    assert status == 0, output
    %{"id" => id, "digest" => digest} = JSON.decode!(output)
    %{id: id, digest: digest}
  end

  test "quota confirmation reserves all attempts and fails closed on missing request evidence",
       context do
    quota_policy = %{
      "usage_mode" => "quota",
      "repetitions" => 1,
      "maximum_requests" => 8,
      "max_requests_per_attempt" => 2,
      "maximum_mean_latency_ms" => 10_000,
      "unknown_cost" => "allow"
    }

    attrs =
      context.attrs
      |> Map.put("budget", %{"usage_mode" => "quota", "maximum_requests" => 8})
      |> Map.put("extension_policy", quota_policy)

    assert {:ok, confirmation} = prepare(%{context | attrs: attrs})
    # This fixture completes without reporting request counts; unknown is not zero.
    assert {:ok,
            %{
              "verdict" => "inconclusive",
              "resources" => %{"passed" => false, "direct_requests" => nil}
            }} = Confirmation.run(confirmation)

    assert {:ok, report} = Tree.read(Path.join(confirmation.root, "report.json"))
    assert {:ok, receipt} = Tree.read(Path.join(confirmation.root, "frozen/confirmation.json"))
    assert {:ok, plan} = Plan.new(receipt["plan"])

    known =
      update_in(report, ["results"], fn rows ->
        Enum.map(rows, &put_in(&1, ["observation", "tool_metrics"], %{"requests" => 2}))
      end)

    assert {:ok, passed} = Evidence.evaluate(plan, quota_policy, receipt["tasks"], known)
    assert passed["verdict"] == "pass"
    assert passed["resources"]["direct_requests"] == 8
    assert passed["resources"]["cost_usd"] == nil

    token_limit = Map.put(quota_policy, "maximum_total_tokens", 1_000)

    assert {:ok,
            %{
              "verdict" => "inconclusive",
              "resources" => %{"passed" => false, "candidate_total_tokens" => nil}
            }} =
             Evidence.evaluate(plan, token_limit, receipt["tasks"], known)

    # Keep the total at eight, exceeding only the per-attempt cap.
    excessive =
      known
      |> put_in(["results", Access.at!(0), "observation", "tool_metrics", "requests"], 3)
      |> put_in(["results", Access.at!(1), "observation", "tool_metrics", "requests"], 1)

    assert {:ok, failed} = Evidence.evaluate(plan, quota_policy, receipt["tasks"], excessive)
    assert failed["verdict"] == "inconclusive"
    assert failed["resources"]["passed"] == false

    quota = receipt["plan"]["budget"]

    for invalid <- [
          Map.put(quota, "maximum_requests", 0),
          Map.put(quota, "maximum_cost_usd", 10),
          Map.merge(quota, %{"maximum_requests" => 0, "maximum_cost_usd" => 10})
        ] do
      assert {:error, :invalid_budget} = Plan.new(Map.put(receipt["plan"], "budget", invalid))
    end

    insufficient =
      attrs
      |> put_in(["budget", "maximum_requests"], 7)
      |> put_in(["extension_policy", "maximum_requests"], 7)

    assert {:error, _} =
             Confirmation.prepare(
               Path.join(context.tmp_dir, "insufficient"),
               context.control,
               context.candidate,
               context.corpus,
               insufficient,
               evaluator_root: context.evaluator
             )
  end

  test "invalid reservations and sample rules leave no confirmation to reopen", context do
    for {path, value, error} <- [
          {["extension_policy"], [], :invalid_confirmation_policy},
          {["extension_policy", "maximum_total_tokens"], 0, :invalid_confirmation_policy},
          {["extension_policy", "max_cost_per_attempt_usd"], 11, :invalid_confirmation_policy},
          {["metric", "minimum_effect"], 0, :invalid_cluster_experiment},
          {["stopping_rule", "minimum_pairs"], 1, :invalid_cluster_experiment}
        ] do
      attrs = put_in(context.attrs, path, value)
      assert {:error, ^error} = prepare(%{context | attrs: attrs})
      refute File.exists?(Path.join(context.tmp_dir, "confirmation"))
    end
  end

  test "exposed cases, related clusters and renamed input duplicates are refused", context do
    {:ok, exposed} =
      Corpus.expose(context.corpus, ["fresh-a"], %{
        consumer_role: "developer",
        consumer_id: "owner"
      })

    assert {:error, :confirmation_case_exposed} = prepare(%{context | corpus: exposed})
    [dev, first, second] = context.corpus.manifest.tasks
    related = %{first | metadata: %{"cluster_id" => "dev"}}

    corpus = %{
      context.corpus
      | manifest: %{context.corpus.manifest | tasks: [dev, related, second]}
    }

    assert {:error, :exposed_cluster} = prepare(%{context | corpus: corpus})
    File.write!(Path.join(first.cwd, "input.txt"), "dev")
    assert {:error, :exposed_case_content} = prepare(context)
  end

  test "frozen evaluator mutation and stale handles fail before exposure", context do
    assert {:ok, confirmation} = prepare(context)

    assert {:error, :frozen_tree_changed} =
             Confirmation.open(confirmation.root, String.duplicate("0", 64))

    File.write!(Path.join(confirmation.root, "frozen/evaluator/grade"), "changed")
    assert {:error, :frozen_tree_changed} = Confirmation.run(confirmation)
    assert {:error, :enoent} = Confirmation.exposure(confirmation)
  end

  test "an interrupted budget-limited comparison consumes exposure and cannot export", context do
    attrs =
      context.attrs
      |> put_in(["budget", "maximum_cost_usd"], 0.1)
      |> put_in(["extension_policy", "maximum_cost_usd"], 0.1)

    assert {:ok, confirmation} = prepare(%{context | attrs: attrs})
    assert {:error, :incomplete_confirmation} = Confirmation.run(confirmation)
    assert {:ok, _exposure} = Confirmation.exposure(confirmation)
    assert {:error, :eexist} = Confirmation.run(confirmation)
    {:ok, report} = Tree.read(Path.join(confirmation.root, "report.json"))
    assert report["execution"]["scheduled"] == 1
    assert report["execution"]["planned"] == 4

    assert {:error, :enoent} =
             Confirmation.export(confirmation, Path.join(context.tmp_dir, "export"))
  end

  test "changing a dependency after evaluation invalidates the confirmed export", context do
    assert {:ok, confirmation} = prepare(context)
    assert {:ok, _result} = Confirmation.run(confirmation)

    File.write!(
      Path.join(
        confirmation.root,
        "frozen/variant/runtime/lemieux/ebin/Elixir.Lemieux.Agent.beam"
      ),
      "changed"
    )

    assert {:error, :frozen_tree_changed} =
             Confirmation.export(confirmation, Path.join(context.tmp_dir, "export"))
  end

  test "unknown usage cannot satisfy a declared dollar requirement", context do
    attrs = put_in(context.attrs, ["extension_policy", "unknown_cost"], "reject")
    assert {:ok, confirmation} = prepare(%{context | attrs: attrs})
    assert {:ok, %{"verdict" => "inconclusive"}} = Confirmation.run(confirmation)

    assert {:error, :confirmation_not_exportable} =
             Confirmation.export(confirmation, Path.join(context.tmp_dir, "export"))
  end

  test "missing attempts invalidate export even if a report digest is replaced", context do
    assert {:ok, confirmation} = prepare(context)
    assert {:ok, _result} = Confirmation.run(confirmation)
    report_path = Path.join(confirmation.root, "report.json")
    result_path = Path.join(confirmation.root, "result.json")
    {:ok, report} = Tree.read(report_path)
    {:ok, result} = Tree.read(result_path)
    report = Map.update!(report, "results", &tl/1)
    File.write!(report_path, JSON.encode!(report))

    File.write!(
      result_path,
      JSON.encode!(Map.put(result, "report_sha256", Contract.digest(report)))
    )

    assert {:error, :incomplete_confirmation} =
             Confirmation.export(confirmation, Path.join(context.tmp_dir, "export"))
  end

  test "repetitions and related cases do not inflate the independent sample", context do
    {:ok, confirmation} = prepare(context)
    {:ok, receipt} = Tree.read(Path.join(confirmation.root, "frozen/confirmation.json"))
    {:ok, plan} = Plan.new(receipt["plan"])
    tasks = Enum.map(receipt["tasks"], &put_in(&1, ["metadata", "cluster_id"], "same-cluster"))

    policy =
      Map.merge(receipt["policy"], %{"repetitions" => 5, "maximum_mean_latency_ms" => 10_000})

    rows =
      for task <- tasks, runtime <- ~w(control variant), attempt <- 1..5 do
        %{
          "task_id" => task["id"],
          "runtime" => runtime,
          "attempt" => attempt,
          "passed" => runtime == "variant",
          "error" => nil,
          "grader" => %{"timed_out" => false},
          # Only candidate attempts count toward the mean, exactly 10 s.
          "wall_time_ms" => if(runtime == "variant", do: 7_000 + 1_000 * attempt, else: 60_000),
          "observation" => %{
            "status" => "completed",
            "frozen_build_sha256" =>
              if(runtime == "variant", do: context.candidate.sha256, else: context.control.sha256)
          }
        }
      end

    report = %{"results" => rows, "execution" => %{"aborted" => false}}
    assert {:ok, result} = Evidence.evaluate(plan, policy, tasks, report)
    assert result["verdict"] == "inconclusive"
    assert result["quality"]["holdout"]["count"] == 1
    assert result["resources"]["candidate_mean_latency_ms"] == 10_000
    assert result["resources"]["passed"]

    stricter = %{policy | "maximum_mean_latency_ms" => 9_999}
    assert {:ok, too_slow} = Evidence.evaluate(plan, stricter, tasks, report)
    refute too_slow["resources"]["passed"]

    [first | rest] = rows
    unsafe = put_in(first, ["observation", "safety_violations"], ["outside_workspace"])

    assert {:ok, unsafe_result} =
             Evidence.evaluate(plan, policy, tasks, %{
               "results" => [unsafe | rest],
               "execution" => %{"aborted" => false}
             })

    assert unsafe_result["verdict"] == "safety_failure"

    expensive = put_in(first, ["observation", "usage"], %{"cost_usd" => 20})

    assert {:ok, costly_result} =
             Evidence.evaluate(plan, policy, tasks, %{
               "results" => [expensive | rest],
               "execution" => %{"aborted" => false}
             })

    assert costly_result["resources"]["cost_usd"] == nil
    assert costly_result["resources"]["observed_cost_usd"] == 20
    assert costly_result["resources"]["passed"] == false
  end

  defp prepare(context) do
    Confirmation.prepare(
      Path.join(context.tmp_dir, "confirmation"),
      context.control,
      context.candidate,
      context.corpus,
      context.attrs,
      evaluator_root: context.evaluator
    )
  end
end
