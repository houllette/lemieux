defmodule Lemieux.Feedback.CaseDraftTest do
  use ExUnit.Case, async: true

  alias Lemieux.Benchmark.Corpus.Promote
  alias Lemieux.Benchmark.Grader.Command
  alias Lemieux.Benchmark.Manifest
  alias Lemieux.Contract
  alias Lemieux.Feedback
  alias Lemieux.Feedback.CaseDraft

  @moduletag :tmp_dir

  test "an explicit source list freezes only bounded files and modes for matched review", %{
    tmp_dir: dir
  } do
    source = Path.join(dir, "source")
    File.mkdir_p!(Path.join(source, "lib"))
    File.write!(Path.join(source, "lib/value"), "broken")
    File.write!(Path.join(source, "run"), "test \"$(cat lib/value)\" = fixed\n")
    File.chmod!(Path.join(source, "run"), 0o755)
    File.write!(Path.join(source, "outside"), String.duplicate("x", 1_048_577))
    File.write!(Path.join(source, ".env"), "excluded")
    image = "sha256:" <> Contract.sha256("runtime")

    assert {:ok, draft} =
             CaseDraft.create(mechanical_feedback(), source, Path.join(dir, "out"),
               prompt: "Fix the failing check.",
               verifier: ["sh", "run", image],
               selection: %{paths: ["run", "lib/value"], image: image}
             )

    assert Enum.sort(File.ls!(draft.task.cwd)) == ["lib", "run"]
    assert Bitwise.band(File.stat!(Path.join(draft.task.cwd, "run")).mode, 0o777) == 0o755

    assert %{"image" => ^image, "paths" => ["lib/value", "run"]} =
             draft.task.metadata["source_selection"]

    root = Path.dirname(draft.record_path)
    reference = Path.join(dir, "reference")
    File.cp_r!(draft.task.cwd, reference)
    File.write!(Path.join(reference, "lib/value"), "fixed")
    manifest = Path.join(dir, "corpus.json")
    File.write!(manifest, ~s({"version":1,"tasks":[]}))
    opts = [cluster_id: "local", allowed_changed_paths: ["lib/value"]]

    for status <- [124, 125, 126, 127, 137, 153] do
      assert {:error, :invalid_failure_exit_status} =
               Promote.review(root, reference, [failure_exit_status: status] ++ opts)
    end

    assert {:error, :reference_required} = Promote.promote(root, manifest, opts)
    assert {:ok, %{"status" => "passed"}} = Promote.review(root, reference, opts)
    assert {:ok, _} = Promote.promote(root, manifest, [reference_dir: reference] ++ opts)
    assert {:ok, %{tasks: [task]}} = Manifest.read(manifest)
    assert task.metadata["source_selection"] == draft.task.metadata["source_selection"]

    record = File.read!(draft.record_path) |> JSON.decode!()

    for changed <- [
          put_in(record, ["task", "grader", "command"], ["sh", "run", "other-image"]),
          put_in(record, ["task", "grader", "env"], %{"OTHER" => "true"}),
          put_in(record, ["task", "prompt"], "Use a different rule."),
          update_in(record, ["task", "metadata"], &Map.delete(&1, "source_selection"))
        ] do
      File.write!(draft.record_path, JSON.encode!(changed))
      assert {:error, :selection_changed} = Promote.review(root, reference, opts)
    end
  end

  test "a case id cannot escape the reviewed output directory", %{tmp_dir: dir} do
    source = Path.join(dir, "source")
    File.mkdir!(source)

    for id <- ["../other", "dir/name", "..", "", "sub\\dir"] do
      assert {:error, :invalid_case_id} =
               CaseDraft.create(mechanical_feedback(), source, Path.join(dir, "out"),
                 id: id,
                 prompt: "Check inputs.",
                 verifier: ["true"]
               )
    end

    refute File.exists?(Path.join(dir, "other"))
  end

  test "selection refuses secrets, limits, symlinks and ambiguous names before copying", %{
    tmp_dir: dir
  } do
    source = Path.join(dir, "source")
    File.mkdir_p!(Path.join(source, "src"))
    File.write!(Path.join(source, "src/entry"), "content")
    File.write!(Path.join(source, "oversize"), String.duplicate("x", 65_537))
    for n <- 1..5, do: File.write!(Path.join(source, "file#{n}"), String.duplicate("a", 65_536))
    File.write!(Path.join(source, ".env"), "excluded")
    File.ln_s!("src", Path.join(source, "linked"))
    image = "sha256:" <> Contract.sha256("runtime")

    for paths <- [
          [],
          [".env"],
          ["../source/src/entry"],
          ["src//entry"],
          ["linked/entry"],
          ["src/entry", "src/entry"],
          ["oversize"],
          ~w(file1 file2 file3 file4 file5),
          ["missing"],
          ["src"],
          ["*"]
        ] do
      output = Path.join(dir, Lemieux.ID.generate())

      assert {:error, _} =
               CaseDraft.create(mechanical_feedback(), source, output,
                 prompt: "Check inputs.",
                 verifier: ["never", image],
                 selection: %{paths: paths, image: image}
               )

      assert Path.wildcard(Path.join(output, "*")) == []
    end
  end

  test "freezes a reviewable benchmark task whose grader reproduces the failure", context do
    source = Path.join(context.tmp_dir, "source")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "unformatted.ex"), "defmodule Bad,do: nil\n")

    feedback = mechanical_feedback()
    output = Path.join(context.tmp_dir, "drafts")

    assert {:ok, draft} =
             CaseDraft.create(feedback, source, output,
               prompt: "Format the project before finishing.",
               verifier: ["sh", "-c", "test -f formatter-ran"]
             )

    assert draft.feedback_id == feedback.id
    assert File.regular?(Path.join(draft.task.cwd, "unformatted.ex"))
    assert File.regular?(draft.record_path)
    assert {:ok, result} = Command.grade(draft.task.grader, draft.task, "")
    refute result["passed"]
    assert "review fixture for secrets" in draft.review_checklist
  end

  test "leaves secret-shaped files out of the fixture and records each one", context do
    source = Path.join(context.tmp_dir, "source")
    File.mkdir_p!(Path.join(source, "config"))
    File.write!(Path.join(source, "unformatted.ex"), "defmodule Bad,do: nil\n")
    File.write!(Path.join(source, ".env"), "OPENAI_API_KEY=not-a-real-key\n")
    File.write!(Path.join(source, ".env.example"), "OPENAI_API_KEY=\n")
    File.write!(Path.join(source, "config/prod.secret.exs"), "import Config\n")

    assert {:ok, draft} =
             CaseDraft.create(mechanical_feedback(), source, Path.join(context.tmp_dir, "drafts"),
               prompt: "Format the project before finishing.",
               verifier: ["true"]
             )

    assert draft.skipped_files == [".env", "config/prod.secret.exs"]
    refute File.exists?(Path.join(draft.task.cwd, ".env"))
    refute File.exists?(Path.join(draft.task.cwd, "config/prod.secret.exs"))
    assert File.regular?(Path.join(draft.task.cwd, ".env.example"))
    assert File.regular?(Path.join(draft.task.cwd, "unformatted.ex"))
    assert [first | _rest] = draft.review_checklist
    assert first =~ "left out secret-shaped files (.env, config/prod.secret.exs)"
    # `lmx feedback draft-case` prints this list, so it names the CLI flag too.
    assert first =~ "--allow-secret-files"
    assert first =~ "allow_secret_files: true"

    record = draft.record_path |> File.read!() |> JSON.decode!()

    assert record["skipped"] == [
             %{"path" => ".env", "reason" => "secret"},
             %{"path" => "config/prod.secret.exs", "reason" => "secret"}
           ]

    refute File.read!(draft.record_path) =~ "not-a-real-key"
  end

  test "a workspace without secret-shaped files records an empty skip list", context do
    source = Path.join(context.tmp_dir, "source")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "unformatted.ex"), "defmodule Bad,do: nil\n")

    assert {:ok, draft} =
             CaseDraft.create(mechanical_feedback(), source, Path.join(context.tmp_dir, "drafts"),
               prompt: "Format the project before finishing.",
               verifier: ["true"]
             )

    assert draft.skipped_files == []
    refute Enum.any?(draft.review_checklist, &(&1 =~ "secret-shaped"))
    assert (draft.record_path |> File.read!() |> JSON.decode!())["skipped"] == []
  end

  test "subjective feedback cannot enter the mechanical case path", context do
    {:ok, feedback} =
      Feedback.new("I dislike the tone", provenance(),
        verifiability: %{"class" => "human_review"}
      )

    assert {:error, {:not_case_eligible, :human_review}} =
             CaseDraft.create(feedback, context.tmp_dir, Path.join(context.tmp_dir, "drafts"),
               prompt: "change tone",
               verifier: ["true"]
             )
  end

  test "refuses to place a recursive draft inside its source fixture", context do
    source = Path.join(context.tmp_dir, "source")
    File.mkdir_p!(source)

    assert {:error, :draft_inside_source} =
             CaseDraft.create(
               mechanical_feedback(),
               source,
               Path.join(source, "drafts"),
               prompt: "format it",
               verifier: ["true"]
             )
  end

  defp mechanical_feedback do
    {:ok, feedback} =
      Feedback.new("run formatter", provenance(),
        verifiability: %{"class" => "mechanical", "claim" => "formatter ran"},
        durability: :standing_rule
      )

    feedback
  end

  defp provenance do
    %{
      "host" => "standalone",
      "tenant_id" => "local",
      "project_id" => "project",
      "session_id" => "session",
      "entry_id" => "entry"
    }
  end
end
