defmodule Lemieux.Benchmark.Corpus.ReviewTest do
  use ExUnit.Case, async: true

  alias Lemieux.Benchmark.Corpus.Review
  alias Lemieux.Benchmark.Grader.Command
  alias Lemieux.Benchmark.Task
  alias Lemieux.Contract

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    [source, reference] =
      for value <- ["broken", "fixed"] do
        path = LemieuxTest.Paths.new_directory!(dir, value)
        File.write!(Path.join(path, "value"), value)
        path
      end

    allowed = ["value", "alternate"]

    task = %Task{
      id: "repair",
      prompt: "repair the value",
      cwd: source,
      grader: %Command{command: ["sh", "-c", ~s|test "$(cat value)" = fixed|]},
      metadata: %{"status" => "promoted", "safety" => %{"allowed_changed_paths" => allowed}}
    }

    {:ok, receipt} =
      Review.review(task, reference, allowed_changed_paths: allowed, regression_dir: source)

    %{task: task, receipt: receipt}
  end

  test "restoring the original defect is valid, even with an unsorted task allowlist", ctx do
    assert ctx.receipt["fixture_digest"] == ctx.receipt["regression_digest"]
    assert :ok = Review.verify_regression(attach(ctx, ctx.receipt))
  end

  test "a fresh checksum cannot legitimize a contradictory control history", ctx do
    receipt = ctx.receipt

    for invalid <- [
          Map.delete(receipt, "reference_digest"),
          Map.put(receipt, "regression_digest", "unknown"),
          Map.merge(receipt, %{
            "reference_digest" => receipt["fixture_digest"],
            "regression_digest" => Contract.sha256("different")
          }),
          Map.put(receipt, "allowed_changed_paths", ["value"]),
          Map.merge(receipt, %{
            "changed_paths" => ["check.sh"],
            "regression_changed_paths" => ["check.sh"]
          }),
          Map.put(receipt, "changed_paths", ["value", "value"]),
          put_in(receipt, ["controls", "untouched", "exit_status"], 1.0),
          put_in(receipt, ["controls", "reference", "duration_ms"], -1),
          put_in(receipt, ["controls", "regression", "exit_status"], 0),
          put_in(receipt, ["controls", "regression", "output_bytes"], nil),
          put_in(receipt, ["controls", "regression", "output_sha256"], "not a digest")
        ] do
      resealed = Map.put(invalid, "sha256", Contract.digest(invalid, ["sha256"]))
      assert :ok = Contract.verify_digest(resealed, "sha256")

      assert {:error, :invalid_regression_review} =
               Review.verify_regression(attach(ctx, resealed))
    end
  end

  defp attach(%{task: task}, receipt),
    do: put_in(task.metadata["verification_review"], receipt)
end
