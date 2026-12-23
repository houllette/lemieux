defmodule Lemieux.CLI.Learning.MechanismArchiveTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.Learning.Mechanism
  alias Lemieux.Contract
  alias Lemieux.Entry
  alias Lemieux.Evidence.Run
  alias Lemieux.Harness.Snapshot
  alias Lemieux.Learning.Qualification
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot
  alias LemieuxTest.QualificationFixtures, as: Fixtures

  @moduletag :tmp_dir
  @model "test:model"

  test "a complete archive earns a receipt for its execution settings only", %{tmp_dir: dir} do
    {plan, report} = archive(dir, "v8")
    assert {:ok, receipt} = Mechanism.audit(dir, plan, report)
    assert receipt["status"] == "passed"
    assert receipt["kind"] == "observed_learning_mechanism/v3"
    assert receipt["evidence_sha256"] == Enum.map(report["rows"], & &1["evidence_sha256"])
    assert receipt["observed_checks"]["profile_exercised"]
    refute receipt["observed_checks"]["procedure_exercised"]
    runtime = put_in(plan["runtime"], ["research_protocol", "stage"], "study")
    assert :ok = Mechanism.gate(receipt, runtime, @model, "medium")

    assert {:error, :matching_mechanism_required} =
             Mechanism.gate(receipt, runtime, @model, "high")

    File.rm!(Path.join(dir, "updating/sessions/proposer.jsonl"))
    assert {:ok, receipt} = Mechanism.audit(dir, plan, report)
    assert receipt["status"] == "not_demonstrated"
    assert receipt["checks"]["profile_exercised"]
    refute receipt["checks"]["observed_lesson_to_execution"]
  end

  test "a matching exposure must reach the proposer even for historical archives", %{tmp_dir: dir} do
    {plan, report} = archive(dir, "v6")
    assert {:ok, %{"status" => "passed"}} = Mechanism.audit(dir, plan, report)

    File.write!(Path.join(dir, "updating/exposure-1.json"), exposure("unrelated"))
    assert {:ok, receipt} = Mechanism.audit(dir, plan, report)
    refute receipt["checks"]["observed_lesson_to_execution"]

    assert {:error, :matching_mechanism_required} =
             Mechanism.gate(receipt, plan["runtime"], @model, "medium")
  end

  test "missing episodes and unverified transcript bytes cannot qualify", %{tmp_dir: dir} do
    {plan, report} = archive(dir, "v8", :altered)
    assert {:error, :incomplete_mechanism_archive} = Mechanism.audit(dir, plan, report)
    {plan, report} = archive(dir, "v8")
    File.rm!(Path.join(dir, "updating/evidence.json"))
    assert {:error, :incomplete_mechanism_archive} = Mechanism.audit(dir, plan, report)
  end

  defp archive(root, protocol, integrity \\ :intact) do
    {:ok, base} = Fixtures.stream_plan(2)

    runtime = %{
      "research_protocol" => %{
        "stage" => "mechanism",
        "id" => "whole_record_research/" <> protocol,
        "profile_search" => true
      }
    }

    {:ok, plan} =
      base
      |> Map.take(
        ~w(id model effort seed_case_ids initial_library_sha256 repetitions allowance alpha claim tasks analysis)
      )
      |> Map.put("ablation", "withheld_proposer_experience/v1")
      |> Map.put("runtime", seal(runtime))
      |> Qualification.plan()

    original = observation("Check the input", "input")
    selected = observation("Check the instructions first", "instructions")

    {:ok, report} =
      Qualification.run(plan, fn context ->
        record_episode(root, context, original, selected, integrity)
      end)

    report = Map.put(report, "warmup_rows", [%{"created_lesson_ids" => ["lesson"]}])
    {plan, seal(Map.delete(report, "sha256"))}
  end

  defp record_episode(root, context, original, selected, integrity) do
    updating? =
      match?(
        %{"arm" => "updating", "task" => %{"id" => "1-learning"}, "repetition" => 1},
        context
      )

    chosen = choose(updating?, original, selected, integrity)

    evidence = %{
      "context" => context,
      "original" => original,
      "selected" => chosen,
      "refinement" => %{"decision" => if(updating?, do: "proposed", else: "unchanged")},
      "retrieval" => %{"selected" => if(updating?, do: [%{"id" => "lesson"}], else: [])}
    }

    dir = Path.join(root, if(updating?, do: "updating", else: Contract.digest(context)))
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "evidence.json"), JSON.encode!(evidence))
    if updating?, do: record_read(dir)

    {:ok,
     Map.merge(Fixtures.row(context), %{
       "qualification_complete" => true,
       "promotion_count" => if(updating?, do: 1, else: 0),
       "rollback_count" => if(updating?, do: 1, else: 0),
       "evidence_sha256" => Contract.digest(evidence)
     })}
  end

  defp observation(system, path) do
    request = Request.new(@model, system: system, tools: [Lemieux.Tools.Read])
    snapshot = Snapshot.build(request)

    entries = [
      Entry.new(:harness_snapshot, Snapshot.to_map(snapshot)),
      Entry.new(
        :request,
        RequestSnapshot.build(request,
          harness_snapshot_id: snapshot.id,
          harness_snapshot_sha256: snapshot.semantic_sha256
        )
      ),
      read(path)
    ]

    {:ok, run} =
      Run.from_entries(entries, %{
        id: path,
        model: @model,
        stop_reason: :stop,
        correlations: %{session_id: "archive", root_session_id: "archive", run_id: path},
        harness_snapshot: snapshot
      })

    transcript =
      Enum.map(
        entries ++ [Entry.new(:run_evidence, Run.to_map(run))],
        &(&1 |> Entry.encode!() |> JSON.decode!())
      )

    %{"transcript" => transcript}
  end

  defp choose(false, original, _selected, _integrity), do: original
  defp choose(true, _original, selected, :intact), do: selected

  defp choose(true, _original, observation, :altered) do
    put_in(
      observation,
      ["transcript", Access.at(2), "payload", "arguments", "path"],
      "substitute"
    )
  end

  defp record_read(dir) do
    File.mkdir_p!(Path.join(dir, "sessions"))

    File.write!(
      Path.join(dir, "sessions/proposer.jsonl"),
      Entry.encode!(read("evidence/lessons/lesson")) <> "\n"
    )

    File.write!(Path.join(dir, "exposure-1.json"), exposure("lesson"))
  end

  defp exposure(id),
    do:
      JSON.encode!(%{
        "consumer_role" => "proposer",
        "source_case_ids" => ["warmup"],
        "derived_artifact_ids" => [id]
      })

  defp read(path),
    do:
      Entry.new(:tool_result, %{
        "name" => "read",
        "arguments" => %{"path" => path},
        "error" => false,
        "output" => "ok",
        "call_id" => "call-1"
      })

  defp seal(map), do: Map.put(map, "sha256", Contract.digest(map))
end
