defmodule Lemieux.Benchmark.Corpus.CohortTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lemieux.Benchmark.Corpus.Cohort
  alias Lemieux.Benchmark.Corpus.Promote
  alias Lemieux.Benchmark.Manifest
  alias Lemieux.CLI.Corpus
  alias Lemieux.Contract
  alias Lemieux.Feedback
  alias Lemieux.Feedback.CaseDraft
  alias Lemieux.Feedback.Store
  alias Lemieux.Feedback.Store.JSONL

  @moduletag :tmp_dir
  @start ~U[2025-12-01 10:00:00Z]

  setup %{tmp_dir: dir} do
    feedback = Path.join(dir, "feedback")
    store = JSONL.new(feedback)
    manifest = Path.join(dir, "manifest.json")
    File.write!(manifest, JSON.encode!(%{"version" => 1, "tasks" => []}))
    %{store: store, feedback: feedback, manifest: manifest}
  end

  test "a short cohort stays open and its aggregate discloses no raw feedback", ctx do
    [one, two] = insert(ctx, 2)
    {:ok, revised} = Feedback.revise(one, %{"note" => "triaged"})
    :ok = Store.append(ctx.store, revised)
    decisions = [reject(one), reject(two)]
    registration = Path.join(ctx.tmp_dir, "start.json")
    ledger = Path.join(ctx.tmp_dir, "decisions.json")
    File.write!(registration, JSON.encode!(%{"start" => DateTime.to_iso8601(@start)}))
    File.write!(ledger, JSON.encode!(decisions))

    bytes =
      capture_io(fn ->
        assert :ok =
                 Corpus.run(["cohort", registration, ledger, "--feedback-dir", ctx.feedback], [])
      end)

    report = JSON.decode!(bytes)
    assert report["status"] == "open"
    assert report["observed"] == 2
    assert report["remaining"] == 18
    assert report["rejections"] == %{"scope" => 2}
    assert report["median_approved_seconds"] == nil
    assert :ok = Contract.verify_digest(report, "sha256")
    refute bytes =~ "PRIVATE"
    refute bytes =~ one.id
    refute bytes =~ ctx.tmp_dir
  end

  test "decisions must cover a contiguous prefix in emission order after registration", ctx do
    [one, two, _] = insert(ctx, 3)
    assert {:ok, %{"pending" => 2}} = Cohort.report(ctx.store, @start, [reject(one)], [])

    for decisions <- [[reject(two)], [reject(one), reject(one)]] do
      assert {:error, :nonconsecutive_feedback} = Cohort.report(ctx.store, @start, decisions, [])
    end

    assert {:error, :nonconsecutive_feedback} =
             Cohort.report(ctx.store, two.created_at, [reject(one)], [])

    for bad <- [
          %{"reason" => "PRIVATE"},
          %{"feedback_sha256" => "altered"},
          %{"reviewer" => nil},
          %{"opened_at" => "yesterday"},
          %{"decided_at" => DateTime.to_iso8601(@start)}
        ] do
      assert {:error, :invalid_review_decision} =
               Cohort.report(ctx.store, @start, [Map.merge(reject(one), bad)], [])
    end
  end

  test "the first twenty stay fixed and a completed shortfall is reported", ctx do
    decisions = Enum.map(insert(ctx, 21), &reject/1)
    assert {:error, :nonconsecutive_feedback} = Cohort.report(ctx.store, @start, decisions, [])

    assert {:ok, %{"status" => "open", "observed" => 20, "remaining" => 0, "pending" => 1}} =
             Cohort.report(ctx.store, @start, Enum.take(decisions, 19), [])

    assert {:ok, %{"status" => "missed", "observed" => 20, "approved" => 0}} =
             Cohort.report(ctx.store, @start, Enum.take(decisions, 20), [])
  end

  test "wall time includes rejections and never overlaps the previous review", ctx do
    [one, two] = insert(ctx, 2)
    first = reject(one)
    second = Map.put(reject(two), "opened_at", first["decided_at"])
    assert {:ok, %{"pending" => 0}} = Cohort.report(ctx.store, @start, [first, second], [])

    {:ok, at, _} = DateTime.from_iso8601(first["decided_at"])
    early = DateTime.add(at, -1, :microsecond) |> DateTime.to_iso8601()
    overlapped = Map.put(second, "opened_at", early)

    assert {:error, :invalid_review_decision} =
             Cohort.report(ctx.store, @start, [first, overlapped], [])
  end

  test "an environmental classification can follow capture without moving the item", ctx do
    [first, second] = insert(ctx, 2)

    {:ok, revised} =
      Feedback.revise(first, %{"note" => "isolated shell reproduction"},
        verifiability: %{"class" => "environmental"}
      )

    :ok = Store.append(ctx.store, revised)
    promote(ctx, revised)
    {:ok, %{tasks: [task]}} = Manifest.read(ctx.manifest)
    decision = Map.put(approve(first, task), "class", "environmental")

    assert {:ok, %{"approved" => 1, "rejections" => %{"scope" => 1}, "observed" => 2}} =
             Cohort.report(ctx.store, @start, [decision, reject(second)], [task])
  end

  test "one fixture cannot earn two approvals through different case ids", ctx do
    [one, two] = insert(ctx, 2)
    promote(ctx, one)
    promote(ctx, two, one.id)
    {:ok, %{tasks: [a, b]}} = Manifest.read(ctx.manifest)
    assert a.id != b.id
    assert a.metadata["fixture_digest"] == b.metadata["fixture_digest"]

    assert {:error, :invalid_review_decision} =
             Cohort.report(ctx.store, @start, [approve(one, a), approve(two, b)], [a, b])
  end

  test "the reviewed class and exact draft revision must exist under the original item", ctx do
    [item] = insert(ctx, 1)
    {:ok, revised} = Feedback.revise(item, %{"note" => "reproduced on the frozen source"})
    promote(ctx, revised)
    {:ok, %{tasks: [task]}} = Manifest.read(ctx.manifest)
    decision = approve(item, task)

    assert {:error, :invalid_review_decision} =
             Cohort.report(ctx.store, @start, [decision], [task])

    :ok = Store.append(ctx.store, revised)
    assert {:ok, %{"approved" => 1}} = Cohort.report(ctx.store, @start, [decision], [task])
    changed = Map.put(decision, "class", "environmental")

    assert {:error, :invalid_review_decision} =
             Cohort.report(ctx.store, @start, [changed], [task])
  end

  test "each approval requires its own reviewed case and wall time includes reproduction", ctx do
    {accepted, declined} = Enum.split(insert(ctx, 20), 10)
    for item <- accepted, do: promote(ctx, item)
    {:ok, %{tasks: tasks}} = Manifest.read(ctx.manifest)
    approved = Enum.zip_with(accepted, tasks, &approve/2)
    decisions = approved ++ Enum.map(declined, &reject/1)
    assert {:ok, result} = Cohort.report(ctx.store, @start, decisions, tasks)
    assert result["status"] == "passed"
    assert result["approved"] == 10
    assert result["median_approved_seconds"] == 1800
    assert result["independent_confirmation"] == false

    late =
      Enum.map(approved, fn item ->
        {:ok, at, _} = DateTime.from_iso8601(item["decided_at"])
        Map.put(item, "decided_at", DateTime.to_iso8601(DateTime.add(at, 1)))
      end)

    assert {:ok, %{"status" => "missed"}} =
             Cohort.report(ctx.store, @start, late ++ Enum.drop(decisions, 10), tasks)

    assert {:error, :invalid_review_decision} =
             Cohort.report(ctx.store, @start, decisions, tl(tasks))

    wrong = Map.put(hd(approved), "case_id", List.last(tasks).id)
    assert {:error, :invalid_review_decision} = Cohort.report(ctx.store, @start, [wrong], tasks)
    changed = Map.put(hd(approved), "review_sha256", "changed")
    assert {:error, :invalid_review_decision} = Cohort.report(ctx.store, @start, [changed], tasks)
  end

  defp insert(ctx, count) do
    for n <- 1..count do
      {:ok, item} =
        Feedback.new(
          "PRIVATE #{n}",
          %{
            "host" => "standalone",
            "tenant_id" => "local",
            "project_id" => "p",
            "session_id" => "s",
            "entry_id" => "e#{n}"
          },
          created_at: DateTime.add(@start, n),
          verifiability: %{"class" => "mechanical"}
        )

      :ok = Store.append(ctx.store, item)
      item
    end
  end

  defp reject(item) do
    opened = DateTime.add(@start, DateTime.diff(item.created_at, @start) * 3600)

    %{
      "id" => item.id,
      "feedback_sha256" => Contract.digest(Feedback.to_map(item)),
      "reviewer" => %{"type" => "model", "id" => "PRIVATE"},
      "status" => "rejected",
      "reason" => "scope",
      "opened_at" => DateTime.to_iso8601(opened),
      "decided_at" => DateTime.to_iso8601(DateTime.add(opened, 1800))
    }
  end

  defp approve(item, task) do
    item
    |> reject()
    |> Map.delete("reason")
    |> Map.merge(%{
      "status" => "approved",
      "case_id" => task.id,
      "class" => "mechanical",
      "review_sha256" => task.metadata["verification_review"]["sha256"]
    })
  end

  defp promote(ctx, item, value \\ nil) do
    source = Path.join(ctx.tmp_dir, item.id)
    File.mkdir!(source)
    File.write!(Path.join(source, "value"), value || item.id)
    ref = source <> "-fixed"
    File.mkdir!(ref)
    File.write!(Path.join(ref, "value"), "ok")

    {:ok, draft} =
      CaseDraft.create(item, source, Path.join(ctx.tmp_dir, "drafts"),
        prompt: "fix",
        verifier: ["sh", "-c", ~s|test "$(cat value)" = ok|]
      )

    {:ok, _} =
      Promote.promote(Path.dirname(draft.record_path), ctx.manifest,
        cluster_id: "cohort",
        allowed_changed_paths: ["value"],
        reference_dir: ref,
        regression_dir: source
      )
  end
end
