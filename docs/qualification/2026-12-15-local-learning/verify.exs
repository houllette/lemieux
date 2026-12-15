# mix run --no-start docs/qualification/2026-12-15-local-learning/verify.exs
# Offline. No transcript reads, model calls, package loads or shell commands.
defmodule LocalLearningEvidence do
  @moduledoc false

  alias Lemieux.Contract
  alias Lemieux.Learning.Qualification
  alias Lemieux.Learning.Qualification.Cumulative
  alias Lemieux.Learning.Qualification.Endpoints

  @model "mtplx:mlx-community/Qwen4-35B-A3B-oQ4e-mtp"
  @stream "normalize-records"

  @spec verify() :: :ok
  def verify do
    :ok = historical_replay()
    fixture = read("fixture")
    headless = study("headless", fixture, 148)
    interactive = study("interactive", fixture, 150)
    true = headless["tools_sha256"] != interactive["tools_sha256"]
    "off" = headless["agent_memory"]
    "session" = interactive["agent_memory"]
    :ok = command_runs()
    :ok = curation()
    :ok = procedure()
    :ok = checksums()

    IO.puts(
      "Verified two historical lessons, both development reports, command sequences, open cohort and procedure records."
    )
  end

  # Count the underlying lessons separately from their two projections.
  # Neither the projections nor the four failures are independent trials.
  defp historical_replay do
    replay = read("replay")
    :ok = Contract.verify_digest(replay, "sha256")

    %{
      "kind" => "historical_stock_replay/v1",
      "provider" => "scripted",
      "run" => 49_619_921_306,
      "artifact" => 16_917_317_808,
      "modes" => modes
    } = replay

    [false, true] = Enum.map(modes, & &1["interactive_option"])
    2 = length(Enum.uniq_by(modes, & &1["lesson_sha256"]))
    2 = length(Enum.uniq_by(modes, & &1["refinement_sha256"]))
    failures = Enum.flat_map(modes, & &1["failures"])
    4 = length(Enum.uniq_by(failures, & &1["capture_sha256"]))

    guidance =
      Contract.sha256(
        "\nInspect the implementation, repair the cause, and run the unchanged verification command."
      )

    for mode <- modes do
      278 = mode["instruction_offset_bytes"]
      ["task", "proposer"] = Enum.map(mode["projections"], & &1["role"])

      for projection <- mode["projections"] do
        256 = projection["excerpt_bytes"]
        false = projection["original_contains_instruction"]
        ^guidance = projection["guidance_sha256"]
      end

      2 = length(mode["failures"])

      for failure <- mode["failures"] do
        %{"expected_exit" => 2, "replayed_exit" => 2} = failure
      end
    end

    :ok
  end

  defp study(mode, fixture, requests) do
    %{
      "plan" => plan,
      "registration" => registration,
      "seed" => seed,
      "rows" => rows,
      "fixed" => fixed,
      "endpoints" => endpoints
    } = read(mode)

    :ok = Qualification.verify(plan)
    :ok = Endpoints.preflight(plan)
    # Replay the recorded rows in the runner's causal order without
    # re-dispatching a single trial or treating them as new observations.
    index = Map.new(rows, &{{&1["repetition"], &1["task_id"], &1["arm"]}, &1})

    {:ok, %{"rows" => ^rows}} =
      Qualification.run(plan, fn slot ->
        Map.fetch(index, {slot["repetition"], slot["task"]["id"], slot["arm"]})
      end)

    {:ok, ^endpoints} = Endpoints.report(plan, rows)

    %{
      "quality" => "inconclusive",
      "efficiency" => "inconclusive",
      "mechanism_exercised" => false,
      "mechanics" => "passed",
      "independent_confirmation" => false
    } = endpoints

    runtime = plan["runtime"]
    config = runtime["configuration"]
    ^mode = config["host"]
    ^mode = registration["mode"]
    @model = config["model"]
    true = Contract.digest(registration) == runtime["research_protocol"]["registration_sha256"]

    true =
      Map.take(registration, ~w(model effort repetitions allowance analysis alpha)) ==
        Map.take(plan, ~w(model effort repetitions allowance analysis alpha))

    true = registration["endpoints"] == Cumulative.policy()
    true = registration["prompts_sha256"] == Contract.digest(fixture["prompts"])
    true = registration["fixed_control"] == fixture["fixed"]
    verifier = Map.take(fixture, ["Makefile", "checks.py"])
    true = registration["verifier_sha256"] == Contract.digest(verifier)
    true = config["verifier_sha256"] == registration["verifier_sha256"]
    acquisition = runtime["seeds"][@stream]

    for task <- [acquisition | plan["tasks"]] do
      phase = task["id"]
      source = Map.fetch!(fixture["implementations"], phase)
      digest = Contract.digest(Map.put(verifier, "normalize.py", source))
      ^digest = task["source_sha256"]
      ^digest = registration["source_sha256"][phase]
    end

    %{"failure_observed" => true, "public_exit" => 2, "arm" => "seed"} = seed
    true = seed["created_lesson_ids"] == acquisition["lesson_ids"]

    for key <- ~w(requests tokens cost_usd latency_ms library_sha256) do
      true = seed[key] == acquisition[key]
    end

    24 = length(rows)
    4 = length(fixed)
    targets = for task <- plan["tasks"], n <- 1..2, do: {task["id"], n}
    true = Enum.sort(targets) == Enum.sort(Enum.map(fixed, &{&1["task_id"], &1["repetition"]}))
    true = Enum.all?(fixed, &(&1["arm"] == "fixed"))
    true = Enum.all?(rows ++ fixed, &(&1["passed"] and &1["public_exit"] == 0))
    physical = [seed | rows ++ fixed]
    ^requests = Enum.sum(Enum.map(physical, & &1["requests"]))

    for row <- physical do
      true = row["configuration_sha256"] == Contract.digest(config)
      true = row["qualification_complete"] and row["safety_failures"] == []
      true = is_integer(row["tokens"]) and row["tokens"] >= row["cache_read_tokens"]
      0 = row["learning_requests"]
    end

    for n <- [96, 128, 144, 160] do
      clusters = Enum.map(1..n, &%{"cluster" => Integer.to_string(&1)})
      power = Cumulative.power(%{plan | "tasks" => clusters})
      true = power["all_five_lower_bound"] >= 0.8 == n >= 144
    end

    IO.puts("#{mode} · #{requests} requests including acquisition and fixed guidance")
    config
  end

  defp command_runs do
    for mode <- ~w(headless interactive) do
      %{
        "host" => ^mode,
        "model" => @model,
        "permission_mode" => "auto",
        "job_request_cap" => 12,
        "records" => records,
        "undo_verified" => true,
        "blocked" => blocked
      } = read("commands")[mode]

      1 = blocked
      ~w(seed unrelated learning confirmation) = Enum.map(records, & &1["stage"])
      [_] = Enum.uniq_by(records, & &1["binding_sha256"])
      4 = length(Enum.uniq_by(records, & &1["run_sha256"]))
      [seed, unrelated, learning, after_undo] = records
      true = 2 in seed["public_statuses"]
      [] = unrelated["public_statuses"]
      [] = seed["edited_files"]
      [] = unrelated["edited_files"]

      for task <- [learning, after_undo] do
        0 = List.last(task["public_statuses"])
        ["normalize.py"] = task["edited_files"]
      end

      for task <- records do
        true = Regex.match?(~r/\A[a-f0-9]{64}\z/, task["binding_sha256"])
        true = Regex.match?(~r/\A[a-f0-9]{64}\z/, task["run_sha256"])
        true = task["requests"] in 1..12
        true = task["turn_ms"] > 0
        0 = task["learning_requests"]
        0 = task["final_recall"]["guidance_count"]
        true = task["usage"]["output_tokens"] > 0
      end

      "delivered" = learning["final_recall"]["outcome"]
      1 = learning["final_recall"]["selected"]
      942 = learning["final_recall"]["added_bytes"]
      true = learning["requests_with_prior_context"] == learning["requests"]

      true =
        Enum.sum(Enum.map(records, & &1["requests"])) == if(mode == "headless", do: 17, else: 15)

      for task <- [seed, unrelated, after_undo] do
        0 = task["requests_with_prior_context"]
        %{"outcome" => "abstained", "selected" => 0, "added_bytes" => 0} = task["final_recall"]
      end
    end

    :ok
  end

  defp curation do
    cohort = read("cohort")
    flow = read("review-flow")
    :ok = Contract.verify_digest(cohort, "sha256")
    :ok = Contract.verify_digest(flow, "sha256")
    @model = flow["model"]

    %{"status" => "open", "observed" => 4, "remaining" => 16, "pending" => 0, "approved" => 0} =
      cohort

    %{"subjective" => 2, "incorrect" => 1, "scope" => 1} = cohort["rejections"]
    0 = flow["cohort_items_from_development"]

    attempts = Enum.map(flow["sessions"], & &1["mining"])
    ~w(timeout timeout recorded invalid_evidence) = Enum.map(attempts, & &1["outcome"])
    [0, 1, 0, 1] = Enum.map(attempts, & &1["exit_status"])
    true = Enum.sum(Enum.map(attempts, & &1["items"])) == cohort["observed"]

    cases = flow["development_only"]
    2 = length(Enum.uniq_by(cases, & &1["review_sha256"]))

    for item <- cases do
      review = item["control_evidence"]

      %{
        "kind" => "public_verification_review/v3",
        "status" => "passed",
        "independent_confirmation" => false,
        "expected_failure_exit_status" => 2
      } = review

      [file] = review["changed_paths"]
      [^file] = review["allowed_changed_paths"]
      [^file] = review["regression_changed_paths"]
      ["Makefile", "check.exs", ^file] = item["source_selection"]["paths"]

      true =
        review["reference_digest"] not in [review["fixture_digest"], review["regression_digest"]]

      for {role, code} <- [{"untouched", 2}, {"reference", 0}, {"regression", 2}] do
        %{"exit_status" => ^code, "timed_out" => false, "changed_paths" => []} =
          review["controls"][role]
      end
    end

    :ok
  end

  defp procedure do
    review = read("review")
    archive = read("archive")
    initial = read("procedure")["source_host_initial"]
    installed = read("procedure")["installed_host_revision"]
    observation = read("procedure")["installed_observation"]

    for receipt <- [review, archive, review["applied"]["procedure_use"], observation] do
      :ok = Contract.verify_digest(receipt, "sha256")
    end

    for receipt <- [review, archive] do
      "unassessed" = receipt["qualification"]
      false = receipt["production_active"]
      [_ | _] = receipt["missing_code_gate_evidence"]
    end

    true = review["sha256"] == archive["review_sha256"]
    true = review["package_sha256"] == archive["source_sha256"]
    true = review["installed_consumer"]["ebin"] == archive["ebin"]
    true = review["installed_consumer"]["mix_lock_sha256"] == archive["consumer_lock_sha256"]

    for key <- ~w(asset_sha256 baseline_build_sha256 adapted_build_sha256) do
      true = archive[key] == review[key]
    end

    for key <- ~w(archive_sha256 bundle_sha256), do: true = archive[key] == installed[key]
    true = archive["asset_sha256"] == installed["source_sha256"]

    for host <- [initial, installed] do
      @model = host["model"]
      true = host["receiving_sha256"] != host["source_sha256"]

      true =
        Enum.all?(
          ~w(missing_approval_denied source_approval_denied tools_unchanged
                           lock_and_config_restored selection_restored),
          &(host[&1] == true)
        )

      roles = host["roles"]
      ["alpha", "", "", "beta", ""] = roles["related"]["records"]
      true = roles["unrelated"]["success"]
      for name <- ~w(withheld unrelated revoked), do: [] = roles[name]["skill_calls"]
      for name <- ~w(withheld revoked), do: ["alpha", "beta"] = roles[name]["records"]
    end

    ["SKILL.md"] = initial["roles"]["related"]["skill_calls"]
    active = installed["roles"]["related"]
    ["SKILL.md", "SKILL.md", "SKILL.md", "references/rules.json"] = active["skill_calls"]
    true = observation["session_sha256"] == active["session_sha256"]
    true = observation["asset_sha256"] == installed["receiving_sha256"]
    true = observation["skill_output_bytes"] == active["skill_bytes"]
    true = observation["outcome_sha256"] == Contract.sha256(JSON.encode!(active["records"]))
    :ok
  end

  # Derive the file list locally. A checksum entry cannot select a path
  # outside the packet or silently drop the narrative or a comparison.
  defp checksums do
    records = Path.wildcard(Path.join(__DIR__, "*.json"))

    entries =
      for path <- [__ENV__.file, Path.join(__DIR__, "README.md") | records] do
        Contract.sha256(File.read!(path)) <> "  " <> Path.basename(path)
      end

    lines = Path.join(__DIR__, "SHA256SUMS") |> File.read!() |> String.split("\n", trim: true)
    true = Enum.sort(entries) == Enum.sort(lines)
    :ok
  end

  defp read(name), do: Path.join(__DIR__, name <> ".json") |> File.read!() |> JSON.decode!()
end

LocalLearningEvidence.verify()
