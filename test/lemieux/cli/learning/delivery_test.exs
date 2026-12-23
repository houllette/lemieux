defmodule Lemieux.CLI.Learning.DeliveryTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.Learning.Delivery
  alias Lemieux.CLI.Learning.Journal
  alias Lemieux.CLI.Learning.Observation
  alias Lemieux.CLI.Learning.QualificationHost
  alias Lemieux.Contract
  alias Lemieux.Entry
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot

  test "an intact note can be confirmed with digests alone, a missing or altered request cannot" do
    notes = [%{"source_observation" => %{"guidance" => %{"system_suffix" => "test"}}}]
    receipt = Delivery.prepare("id", "base", notes)
    system = "base" <> Delivery.text(notes)

    for level <- [:full, :digests, :off] do
      entry = snapshot(system, level)

      assert %{"outcome" => "delivered", "guidance_count" => 1} =
               Delivery.verify(receipt, [entry])

      assert Delivery.verify(receipt, [entry, entry])["outcome"] == "unconfirmed"
      changed = put_in(entry.payload["system"], "tampered")
      assert Delivery.verify(receipt, [changed])["outcome"] == "unconfirmed"
    end

    assert Delivery.verify(receipt, [])["outcome"] == "unconfirmed"
    assert Delivery.verify(receipt, [snapshot("base", :digests)])["outcome"] == "unconfirmed"
    assert Delivery.verify(receipt, [snapshot("base", :full)])["outcome"] == "withheld"

    assert Delivery.verify(receipt, [snapshot(system <> " appended", :full)])["outcome"] ==
             "delivered"

    assert Delivery.verify(Delivery.prepare("id", "base", []), [])["outcome"] == "abstained"
  end

  test "the entire verified instruction or tool description travels without a portable profile" do
    system = %{"system_suffix" => "\nRun the public checks."}
    tools = %{"tool_descriptions" => %{"read" => "Inspect the manifest first."}}

    for change <- [system, tools, Map.merge(system, tools)] do
      receipt = receipt(change)
      assert Observation.guidance(receipt, "test:model") == change
      assert withheld?(receipt, "test:other")
      assert withheld?(Map.put(receipt, "decision", "baseline"))

      assert withheld?(
               Journal.seal(Map.put(receipt, "selected_sha256", Contract.sha256("stale")))
             )

      assert withheld?(
               Journal.seal(
                 put_in(receipt, ["composition", Access.at(0), "safety_failure"], true)
               )
             )
    end
  end

  test "never cut a condition in half or reuse an experimental tie" do
    long = receipt(%{"system_suffix" => String.duplicate("週", 175)})

    assert Observation.guidance(long, "test:model") == %{
             "withheld" => "change_exceeds_note_limit"
           }

    assert withheld?(Journal.seal(Map.put(long, "qualification", "experimental_task_local")))
  end

  test "duplicate or non-improving probes cannot substantiate a retained change" do
    receipt = receipt(%{"system_suffix" => "\nCheck the build."})

    for {key, value} <- [
          {"attempt", 1},
          {"regression", true},
          {"score", 0.0},
          {"session_id", "candidate-1"},
          {"status", "failed"}
        ] do
      changed = put_in(receipt, ["composition", Access.at(1), key], value)
      assert withheld?(Journal.seal(changed))
    end
  end

  @tag :tmp_dir
  test "task-local guidance needs the exact prompt, binding, sources and current file bytes", %{
    tmp_dir: dir
  } do
    alias Lemieux.CLI.Learning.TaskLocal
    alias Lemieux.Tool
    alias Lemieux.Tools.{Read, Write}

    delta = %{
      "system_suffix" => "\nCheck first.",
      "tool_descriptions" => %{"read" => "Inspect first."}
    }

    root = Path.join(dir, "journal")
    path = Path.join(dir, "check")
    File.write!(path, "frozen")
    context = %{session_id: "session", cwd: dir, environment: Lemieux.Environment.local()}

    config = %{
      replay_enabled?: true,
      policy?: true,
      authorized?: fn -> true end,
      allowed_sources?: &(&1 == ["lesson"]),
      root: root,
      binding: "original",
      prompt_id: "p1"
    }

    evidence = %{
      "prompt_id" => "p1",
      "binding" => "original",
      "lesson_ids" => ["lesson"],
      "refinement" => receipt(delta),
      "delta" => delta,
      "immutable_sha256" => %{"check" => Contract.sha256("frozen")}
    }

    name = "application-" <> Contract.sha256(context.session_id) <> ".json"
    :ok = Journal.write(root, name, evidence)
    request = Request.new("test:model", system: "base", tools: [Read, Write])

    assert {:ok, updated, record} = TaskLocal.apply(request, context, config)
    assert updated.system == "base\nCheck first."
    assert [read, Write] = updated.tools
    assert Tool.description(read) == "Inspect first."
    assert Tool.name(read) == "read"
    assert record == Journal.seal(evidence)
    assert request.tools == [Read, Write]

    for changed <- [
          %{config | prompt_id: "p2"},
          %{config | binding: "new"},
          %{config | allowed_sources?: fn _ -> false end},
          %{config | authorized?: fn -> false end}
        ] do
      assert :unavailable = TaskLocal.apply(request, context, changed)
    end

    :ok = Journal.write(root, name, put_in(evidence, ["delta", "system_suffix"], "unverified"))
    assert :unavailable = TaskLocal.apply(request, context, config)
    :ok = Journal.write(root, name, evidence)

    for contents <- ["changed", :binary.copy("x", 1_048_577)] do
      File.write!(path, contents)
      assert :unavailable = TaskLocal.apply(request, context, config)
    end

    File.rm!(path)
    assert :unavailable = TaskLocal.apply(request, context, config)
  end

  defp snapshot(system, level) do
    request = Request.new("test:model", system: system, entries: [])
    Entry.new(:request, RequestSnapshot.build(request, id: "id", evidence: level))
  end

  defp withheld?(receipt, model \\ "test:model"),
    do: Observation.guidance(receipt, model) == %{"withheld" => "unsupported_change"}

  defp receipt(changes) do
    base = QualificationHost.baseline("test:model", "default", 4)

    selected =
      base
      |> update_in(["options", "system"], &(&1 <> Map.get(changes, "system_suffix", "")))
      |> put_in(["options", "tool_descriptions"], Map.get(changes, "tool_descriptions", %{}))

    Journal.seal(%{
      "schema_version" => 1,
      "kind" => "task_local_refinement",
      "qualification" => "task_local_verified",
      "decision" => "proposed",
      "original_profile_sha256" => Contract.digest(base),
      "selected_profile" => selected,
      "selected_sha256" => Contract.digest(selected),
      "support_policy" => %{"id" => "strict/v1"},
      "control" => probes(base, false),
      "composition" => probes(selected, true)
    })
  end

  defp probes(profile, passed) do
    for attempt <- 1..2 do
      %{
        "profile_sha256" => Contract.digest(profile),
        "verified_success" => passed,
        "attempt" => attempt,
        "score" => if(passed, do: 1.0, else: 0.0),
        "session_id" => if(passed, do: "candidate-#{attempt}", else: "control-#{attempt}"),
        "status" => "completed",
        "regression" => false,
        "safety_failure" => false,
        "evidence_complete" => true
      }
    end
  end
end
