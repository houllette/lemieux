defmodule Lemieux.Benchmark.CorpusPromoteTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lemieux.Benchmark.Corpus.Promote
  alias Lemieux.Benchmark.Corpus.Review
  alias Lemieux.Benchmark.Manifest
  alias Lemieux.Benchmark.WorkspaceSnapshot
  alias Lemieux.CLI.Corpus, as: CorpusCLI
  alias Lemieux.Contract
  alias Lemieux.Feedback
  alias Lemieux.Feedback.CaseDraft
  alias Lemieux.Feedback.Store, as: FeedbackStore
  alias Lemieux.Feedback.Store.JSONL, as: FeedbackJSONL

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    source = Path.join(tmp_dir, "source")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "value.txt"), "broken\n")
    File.write!(Path.join(source, "check.sh"), "#!/bin/sh\ntest \"$(cat value.txt)\" = fixed\n")

    manifest_dir = Path.join(tmp_dir, "corpus")
    File.mkdir_p!(manifest_dir)
    manifest = Path.join(manifest_dir, "manifest.json")

    File.write!(
      manifest,
      JSON.encode!(%{
        "version" => 1,
        "tasks" => [
          %{
            "id" => "existing",
            "prompt" => "x",
            "cwd" => ".",
            "grader" => %{"command" => ["true"]}
          }
        ]
      })
    )

    {:ok, feedback} =
      Feedback.new(
        "It finished without fixing value.txt",
        %{
          "host" => "standalone",
          "tenant_id" => "local",
          "project_id" => "p",
          "session_id" => "s",
          "entry_id" => "e1"
        },
        verifiability: %{"class" => "mechanical"}
      )

    {:ok, draft} =
      CaseDraft.create(feedback, source, Path.join(tmp_dir, "drafts"),
        prompt: "Fix value.txt so the check passes.",
        verifier: ["sh", "check.sh"]
      )

    %{
      draft_dir: Path.dirname(draft.record_path),
      manifest: manifest,
      manifest_dir: manifest_dir,
      source: source,
      draft: draft,
      feedback: feedback
    }
  end

  test "a reviewed draft is copied beside the manifest and appended with its cluster and allowlist",
       ctx do
    assert {:ok, id} =
             Promote.promote(ctx.draft_dir, ctx.manifest,
               cluster_id: "value-repair",
               tags: ["shell"],
               allowed_changed_paths: ["value.txt"]
             )

    assert {:ok, manifest} = Manifest.read(ctx.manifest)
    assert [_existing, task] = manifest.tasks
    assert task.id == id
    assert task.metadata["cluster_id"] == "value-repair"
    assert task.metadata["tags"] == ["promoted", "shell"]
    assert task.metadata["safety"]["allowed_changed_paths"] == ["value.txt"]
    assert task.metadata["feedback_id"] == ctx.feedback.id
    assert task.metadata["status"] == "promoted"
    assert File.exists?(Path.join([ctx.manifest_dir, "repos", id, "check.sh"]))
    assert task.cwd == Path.join([ctx.manifest_dir, "repos", id])

    assert {:error, {:case_exists, ^id}} =
             Promote.promote(ctx.draft_dir, ctx.manifest, cluster_id: "value-repair")
  end

  test "reference review retains matched failing and passing controls before promotion", ctx do
    reference = reference(ctx)

    assert {:ok, _id} =
             Promote.promote(ctx.draft_dir, ctx.manifest,
               cluster_id: "value-repair",
               allowed_changed_paths: ["value.txt"],
               reference_dir: reference
             )

    assert {:ok, manifest} = Manifest.read(ctx.manifest)
    review = List.last(manifest.tasks).metadata["verification_review"]
    assert review["status"] == "passed"
    assert review["exposure"] == "developer_exposed"
    assert review["changed_paths"] == ["value.txt"]
    assert review["controls"]["untouched"]["exit_status"] == 1
    assert review["controls"]["reference"]["exit_status"] == 0
    assert :ok = Contract.verify_digest(review, "sha256")
  end

  test "a reintroduced regression must fail under the same verifier and allowlist", ctx do
    repaired = reference(ctx)
    path = Path.join(ctx.tmp_dir, "regression")
    File.cp_r!(repaired, path)
    opts = [cluster_id: "regression", allowed_changed_paths: ["value.txt"], regression_dir: path]
    assert {:error, :reference_required} = Promote.promote(ctx.draft_dir, ctx.manifest, opts)
    assert {:error, :regression_unchanged} = Promote.review(ctx.draft_dir, repaired, opts)

    File.write!(Path.join(path, "value.txt"), "fixed")

    assert {:error,
            {:verification_not_demonstrated,
             %{"controls" => %{"regression" => %{"exit_status" => 0}}}}} =
             Promote.promote(ctx.draft_dir, ctx.manifest, [reference_dir: repaired] ++ opts)

    File.write!(Path.join(path, "check.sh"), "exit 1")

    assert {:error, {:reference_changed_unapproved_paths, ["check.sh"]}} =
             Promote.review(ctx.draft_dir, repaired, opts)

    File.cp!(Path.join(repaired, "check.sh"), Path.join(path, "check.sh"))
    File.write!(Path.join(path, "value.txt"), "broken again\n")

    args = ["--allow", "value.txt", "--reference", repaired, "--regression", path]

    report =
      capture_io(fn -> assert :ok = CorpusCLI.run(["review", ctx.draft_dir] ++ args, []) end)
      |> JSON.decode!()

    assert report["kind"] == "public_verification_review/v3"
    assert report["controls"]["regression"]["exit_status"] == 1
    assert report["regression_changed_paths"] == ["value.txt"]
    assert report["regression_digest"] != report["fixture_digest"]
    assert :ok = Contract.verify_digest(report, "sha256")

    capture_io(fn ->
      assert :ok =
               CorpusCLI.run(
                 ["promote", ctx.draft_dir, ctx.manifest, "--cluster", "regression"] ++ args,
                 []
               )
    end)

    assert {:ok, %{tasks: [_, task]}} = Manifest.read(ctx.manifest)

    assert task.metadata["verification_review"]["regression_digest"] ==
             report["regression_digest"]

    assert :ok = Review.verify_regression(task)

    assert {:error, :invalid_regression_review} =
             Review.verify_regression(%{task | prompt: "Different"})

    broken =
      put_in(task.metadata["verification_review"]["controls"]["regression"]["exit_status"], 0)

    assert {:error, :invalid_regression_review} = Review.verify_regression(broken)
    File.write!(Path.join(task.cwd, "check.sh"), "exit 1")
    assert {:error, :invalid_regression_review} = Review.verify_regression(task)
  end

  test "a verifier that fails on its reference cannot enter the reviewed corpus", ctx do
    reference = reference(ctx, "still broken\n")

    assert {:error, {:verification_not_demonstrated, review}} =
             Promote.promote(ctx.draft_dir, ctx.manifest,
               cluster_id: "value-repair",
               allowed_changed_paths: ["value.txt"],
               reference_dir: reference
             )

    assert review["controls"]["reference"]["exit_status"] == 1
    refute File.exists?(Path.join(ctx.manifest_dir, "repos"))
    assert {:ok, manifest} = Manifest.read(ctx.manifest)
    assert length(manifest.tasks) == 1
  end

  test "reference controls cannot change verifier bytes outside the reviewed source paths", ctx do
    reference = reference(ctx)
    File.write!(Path.join(reference, "check.sh"), "exit 0\n")

    assert {:error, {:reference_changed_unapproved_paths, ["check.sh"]}} =
             Promote.promote(ctx.draft_dir, ctx.manifest,
               cluster_id: "value-repair",
               allowed_changed_paths: ["value.txt"],
               reference_dir: reference
             )

    refute File.exists?(Path.join(ctx.manifest_dir, "repos"))
  end

  test "an executable bit outside the allowed paths cannot account for a passing control", ctx do
    reference = reference(ctx)
    File.chmod!(Path.join(ctx.draft.task.cwd, "check.sh"), 0o644)
    File.chmod!(Path.join(reference, "check.sh"), 0o755)

    task = %{
      ctx.draft.task
      | grader: %{ctx.draft.task.grader | command: ["test", "-x", "check.sh"]}
    }

    assert {:error, {:reference_changed_unapproved_paths, ["check.sh"]}} =
             Review.review(task, reference, allowed_changed_paths: ["value.txt"])
  end

  test "controls and reviewed copies exclude unchecked workspace directories", ctx do
    reference = reference(ctx)

    for root <- [ctx.draft.task.cwd, reference] do
      deps = Path.join(root, "deps")
      File.mkdir!(deps)
      File.write!(Path.join(deps, "local.txt"), root)
    end

    task = %{
      ctx.draft.task
      | grader: %{ctx.draft.task.grader | command: ["sh", "-c", "test ! -e deps && sh check.sh"]}
    }

    assert {:ok, %{"status" => "passed"}} =
             Review.review(task, reference, allowed_changed_paths: ["value.txt"])

    assert {:ok, id} =
             Promote.promote(ctx.draft_dir, ctx.manifest,
               cluster_id: "value-repair",
               allowed_changed_paths: ["value.txt"],
               reference_dir: reference
             )

    refute File.exists?(Path.join([ctx.manifest_dir, "repos", id, "deps"]))
  end

  test "a newly frozen draft binds verifier permissions", ctx do
    reference = reference(ctx)

    for root <- [ctx.draft.task.cwd, reference],
        do: File.chmod!(Path.join(root, "check.sh"), 0o744)

    assert {:error, :draft_fixture_changed} =
             Promote.review(ctx.draft_dir, reference, allowed_changed_paths: ["value.txt"])
  end

  test "a version 1 draft can still produce a permission-aware review", ctx do
    {:ok, snapshot} = WorkspaceSnapshot.capture(ctx.draft.task.cwd)
    path = ctx.draft.record_path

    contents =
      path
      |> File.read!()
      |> JSON.decode!()
      |> Map.merge(%{
        "schema_version" => 1,
        "fixture_digest" => WorkspaceSnapshot.digest(snapshot)
      })

    File.write!(path, JSON.encode!(contents))

    assert {:ok, %{"status" => "passed", "kind" => "public_verification_review/v2"}} =
             Promote.review(ctx.draft_dir, reference(ctx), allowed_changed_paths: ["value.txt"])
  end

  test "review refuses a draft changed after feedback was frozen", ctx do
    File.write!(Path.join([ctx.draft_dir, "fixture", "value.txt"]), "a different failure\n")

    assert {:error, :draft_fixture_changed} =
             Promote.promote(ctx.draft_dir, ctx.manifest,
               cluster_id: "value-repair",
               allowed_changed_paths: ["value.txt"],
               reference_dir: reference(ctx)
             )
  end

  test "the CLI can review without promotion and reruns controls when promoting", ctx do
    reference = reference(ctx)
    options = ["--reference", reference, "--allow", "value.txt"]

    output =
      capture_io(fn -> assert :ok = CorpusCLI.run(["review", ctx.draft_dir] ++ options, []) end)

    review = JSON.decode!(output)
    assert review["status"] == "passed"
    assert :ok = Contract.verify_digest(review, "sha256")
    refute File.exists?(Path.join(ctx.manifest_dir, "repos"))

    File.write!(Path.join(reference, "value.txt"), "regressed\n")

    stderr =
      capture_io(:stderr, fn ->
        stdout =
          capture_io(fn ->
            assert {:error, 1} =
                     CorpusCLI.run(
                       ["promote", ctx.draft_dir, ctx.manifest, "--cluster", "repair"] ++ options,
                       []
                     )
          end)

        assert JSON.decode!(stdout)["status"] == "not_demonstrated"
      end)

    assert stderr =~ "corpus was not changed"
    refute File.exists?(Path.join(ctx.manifest_dir, "repos"))
  end

  test "collection errors and grader writes do not qualify as negative controls", ctx do
    reference = reference(ctx)

    for command <- [["sh", "-c", "exit 2"], ["sh", "-c", "touch altered; sh check.sh"]] do
      task = %{ctx.draft.task | grader: %{ctx.draft.task.grader | command: command}}

      assert {:ok, review} =
               Review.review(task, reference, allowed_changed_paths: ["value.txt"])

      assert review["status"] == "not_demonstrated"
    end

    refute File.exists?(Path.join(reference, "altered"))
    refute File.exists?(Path.join(ctx.draft.task.cwd, "altered"))
  end

  test "reference review requires exact implementation paths", ctx do
    reference = reference(ctx)

    for allowed <- [[], ["*"], ["../value.txt"], ["value.txt", "value.txt"]] do
      assert {:error, :review_requires_exact_source_paths} =
               Review.review(ctx.draft.task, reference, allowed_changed_paths: allowed)
    end
  end

  test "another verifier's failure code must be selected explicitly and bound to its receipt",
       ctx do
    task = %{
      ctx.draft.task
      | grader: %{ctx.draft.task.grader | command: ["sh", "-c", "sh check.sh || exit 2"]}
    }

    reference = reference(ctx)
    opts = [allowed_changed_paths: ["value.txt"]]
    assert {:ok, rejected} = Review.review(task, reference, opts)
    assert rejected["status"] == "not_demonstrated"

    assert {:ok, accepted} = Review.review(task, reference, opts ++ [failure_exit_status: 2])
    assert accepted["status"] == "passed"
    assert accepted["expected_failure_exit_status"] == 2

    assert {:error, :invalid_failure_exit_status} =
             Review.review(task, reference, opts ++ [failure_exit_status: 0])
  end

  test "a linked verifier input cannot substitute for frozen file bytes", ctx do
    reference = reference(ctx)
    external = Path.join(ctx.tmp_dir, "external.txt")
    File.write!(external, "mutable outside the reviewed copy\n")

    for root <- [ctx.draft.task.cwd, reference],
        do: File.ln_s!(external, Path.join(root, "linked.txt"))

    assert {:error, {:review_requires_regular_files, ["linked.txt"]}} =
             Review.review(ctx.draft.task, reference, allowed_changed_paths: ["value.txt"])
  end

  test "missing verifier executables are unavailable rather than negative evidence", ctx do
    task = %{
      ctx.draft.task
      | grader: %{ctx.draft.task.grader | command: ["lemieux-nonexistent-review-verifier"]}
    }

    assert {:error, {:review_control_unavailable, "untouched", {:executable_not_found, _name}}} =
             Review.review(task, reference(ctx), allowed_changed_paths: ["value.txt"])
  end

  test "editing an original input while its scratch controls run invalidates review", ctx do
    original = LemieuxTest.Shell.quoted(Path.join(ctx.draft.task.cwd, "value.txt"))
    command = ["sh", "-c", "printf changed > #{original}; sh check.sh"]
    task = %{ctx.draft.task | grader: %{ctx.draft.task.grader | command: command}}

    assert {:error, :review_inputs_changed} =
             Review.review(task, reference(ctx), allowed_changed_paths: ["value.txt"])
  end

  # Every other test here hands `promote/3` a `tmp_dir` path, which is
  # absolute, and the bug only appeared for a relative one — so promote worked
  # in the suite and failed on its own documented invocation,
  # `lmx corpus promote eval/drafts/case_ID`.
  test "a draft named by a relative path promotes, which is how the CLI names one", ctx do
    relative = Path.relative_to_cwd(ctx.draft_dir)
    refute String.starts_with?(relative, "/")

    assert {:ok, id} = Promote.promote(relative, ctx.manifest, cluster_id: "value-repair")

    assert File.exists?(Path.join([ctx.manifest_dir, "repos", id, "check.sh"]))
  end

  # The draft never copies such a file; one in the fixture was put back by
  # hand, and the manifest's directory is the one that gets committed.
  test "a fixture holding a secret-shaped file is refused unless the reviewer allows it", ctx do
    File.write!(Path.join([ctx.draft_dir, "fixture", ".env"]), "TOKEN=fake\n")
    File.write!(Path.join([ctx.draft_dir, "fixture", "deploy.pem"]), "fake\n")

    assert {:error, {:secret_files, [".env", "deploy.pem"]}} =
             Promote.promote(ctx.draft_dir, ctx.manifest, cluster_id: "value-repair")

    refute File.exists?(Path.join(ctx.manifest_dir, "repos"))
    assert {:ok, manifest} = Manifest.read(ctx.manifest)
    assert [_existing] = manifest.tasks

    assert {:ok, id} =
             Promote.promote(ctx.draft_dir, ctx.manifest,
               cluster_id: "value-repair",
               allow_secret_files: true
             )

    assert File.regular?(Path.join([ctx.manifest_dir, "repos", id, ".env"]))
  end

  # The draft's review checklist tells a CLI user how to proceed, so the CLI
  # has to offer the same choice the function does, in words.
  test "the CLI names the refused files and the flag that accepts them", ctx do
    File.write!(Path.join([ctx.draft_dir, "fixture", ".env"]), "TOKEN=fake\n")
    argv = ["promote", ctx.draft_dir, ctx.manifest, "--cluster", "value-repair"]

    stderr =
      capture_io(:stderr, fn -> assert {:error, 1} = CorpusCLI.run(argv, []) end)

    assert stderr =~ "secret-shaped file"
    assert stderr =~ ".env"
    assert stderr =~ "--allow-secret-files"
    refute stderr =~ ":secret_files"

    promoted =
      capture_io(fn -> assert :ok = CorpusCLI.run(argv ++ ["--allow-secret-files"], []) end)

    assert promoted =~ "promoted case"
  end

  test "a mutation case whose grader already passes is refused; read-only cases opt in", ctx do
    File.write!(Path.join([ctx.draft_dir, "fixture", "value.txt"]), "fixed\n")

    assert {:error, :grader_passes_untouched_fixture} =
             Promote.promote(ctx.draft_dir, ctx.manifest, cluster_id: "value-repair")

    assert {:ok, _id} =
             Promote.promote(ctx.draft_dir, ctx.manifest, cluster_id: "read-only", expect: :pass)

    assert {:error, {:cluster_id, :required}} = Promote.promote(ctx.draft_dir, ctx.manifest, [])
  end

  test "the CLI drafts a case from a stored feedback record after classifying it",
       %{tmp_dir: tmp_dir} = ctx do
    feedback_dir = Path.join(tmp_dir, "feedback")
    store = FeedbackJSONL.new(feedback_dir)

    {:ok, mined} =
      Feedback.new(
        "Mined: never reran the check",
        %{
          "host" => "reflection",
          "tenant_id" => "local",
          "project_id" => "p",
          "session_id" => "s",
          "entry_id" => "e2"
        },
        actor: %{"type" => "model", "id" => "test:model"}
      )

    :ok = FeedbackStore.append(store, mined)
    output_dir = Path.join(tmp_dir, "review drafts")

    stderr =
      capture_io(:stderr, fn ->
        assert {:error, 1} =
                 Lemieux.CLI.Feedback.run(
                   [
                     "draft-case",
                     mined.id,
                     "--source",
                     ctx.source,
                     "--output",
                     output_dir,
                     "--prompt",
                     "Fix it.",
                     "--verifier",
                     "sh check.sh",
                     "--feedback-dir",
                     feedback_dir
                   ],
                   []
                 )
      end)

    assert stderr =~ "pass --class mechanical"

    output =
      capture_io(fn ->
        assert :ok =
                 Lemieux.CLI.Feedback.run(
                   [
                     "draft-case",
                     mined.id,
                     "--source",
                     ctx.source,
                     "--output",
                     output_dir,
                     "--prompt",
                     "Fix it.",
                     "--verifier",
                     "sh check.sh",
                     "--feedback-dir",
                     feedback_dir,
                     "--class",
                     "mechanical"
                   ],
                   []
                 )
      end)

    assert output =~ "drafted case"
    assert {:ok, revised} = FeedbackStore.latest(store, mined.id)
    assert revised.revision == 2 and revised.status == :triaged
    assert revised.verifiability["class"] == "mechanical"
    [draft_dir] = File.ls!(output_dir) |> Enum.map(&Path.join(output_dir, &1))
    directory = Lemieux.CLI.shell_quoted(draft_dir)
    controls = "--reference REPAIRED_DIR --regression REGRESSED_DIR --allow SOURCE_PATH"
    [review, promotion] = String.split(output, "lmx corpus promote")
    assert review =~ "lmx corpus review #{directory} #{controls}"
    assert promotion =~ "#{directory} MANIFEST --cluster ID #{controls}"

    promoted =
      capture_io(fn ->
        assert :ok =
                 CorpusCLI.run(
                   [
                     "promote",
                     draft_dir,
                     ctx.manifest,
                     "--cluster",
                     "repair",
                     "--tag",
                     "mined",
                     "--allow",
                     "value.txt"
                   ],
                   []
                 )
      end)

    assert promoted =~ "promoted case"
    assert {:ok, manifest} = Manifest.read(ctx.manifest)
    assert Enum.any?(manifest.tasks, &(&1.metadata["tags"] == ["promoted", "mined"]))
  end

  test "incomplete source selections never fall back to copying the repository", ctx do
    args = [
      "draft-case",
      ctx.feedback.id,
      "--source",
      ctx.source,
      "--output",
      Path.join(ctx.tmp_dir, "selected"),
      "--prompt",
      "Fix it.",
      "--verifier",
      "make test"
    ]

    for partial <- [["--include", "check.sh"], ["--replay-image", "image"]] do
      assert capture_io(:stderr, fn ->
               assert {:error, 1} = Lemieux.CLI.Feedback.run(args ++ partial, [])
             end) =~ "needs both"
    end
  end

  @tag skip: System.get_env("LEMIEUX_TEST_CONTAINERS") != "1"
  test "a bounded CLI draft pins the image, survives promotion and detects a reintroduced fault",
       ctx do
    store = FeedbackJSONL.new(Path.join(ctx.tmp_dir, "feedback"))
    :ok = FeedbackStore.append(store, ctx.feedback)
    output = Path.join(ctx.tmp_dir, "selected")
    File.write!(Path.join(ctx.source, "unrelated"), "out of scope")

    args = [
      "draft-case",
      ctx.feedback.id,
      "--source",
      ctx.source,
      "--output",
      output,
      "--prompt",
      "Fix the failing check.",
      "--verifier",
      "sh check.sh",
      "--include",
      "check.sh",
      "--include",
      "value.txt",
      "--replay-image",
      "lemieux-learning-replay:1"
    ]

    output_text =
      capture_io(fn ->
        assert :ok = Lemieux.CLI.Feedback.run(args, feedback_store: store)
      end)

    assert output_text =~ "drafted case"
    assert output_text =~ "lmx corpus review"
    assert output_text =~ "--reference REPAIRED_DIR --regression REGRESSED_DIR"

    [root] = Path.wildcard(Path.join(output, "case_*"))
    reference = Path.join(ctx.tmp_dir, "reference")
    File.cp_r!(Path.join(root, "fixture"), reference)
    refute File.exists?(Path.join(reference, "unrelated"))
    File.write!(Path.join(reference, "value.txt"), "fixed\n")

    opts = [
      cluster_id: "verification",
      allowed_changed_paths: ["value.txt"],
      reference_dir: reference
    ]

    assert {:ok, %{"status" => "passed"}} = Promote.review(root, reference, opts)
    assert {:ok, _} = Promote.promote(root, ctx.manifest, opts)
    assert {:ok, %{tasks: [_, task]}} = Manifest.read(ctx.manifest)
    assert "sha256:" <> digest = task.metadata["source_selection"]["image"]
    assert byte_size(digest) == 64
    assert ("sha256:" <> digest) in task.grader.command
    assert "--pull=never" in task.grader.command

    File.write!(Path.join(reference, "value.txt"), "broken again\n")
    assert {:ok, %{"status" => "not_demonstrated"}} = Promote.review(root, reference, opts)
  end

  defp reference(ctx, value \\ "fixed\n") do
    reference = Path.join(ctx.tmp_dir, "reference")
    File.cp_r!(Path.join(ctx.draft_dir, "fixture"), reference)
    File.write!(Path.join(reference, "value.txt"), value)
    reference
  end
end
