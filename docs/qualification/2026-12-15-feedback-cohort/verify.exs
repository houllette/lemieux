# Run with mix run --no-start from the repository root.
# These aggregates can be checked without private records or a model provider.
defmodule FeedbackCohortEvidence do
  @moduledoc false

  alias Lemieux.Contract

  @model "mtplx:mlx-community/Qwen4-35B-A3B-oQ4e-mtp"
  @registration "b97a6836edc9ed51c83b27ba8696566c632abef1bfb57680cf416d35d9e7c46e"
  @previous "../2026-12-15-local-learning"

  @spec verify() :: :ok
  def verify do
    cohort = record("cohort.json")
    flow = record("flow.json")
    validation = record("validation.json")

    :ok = verify_files()
    :ok = verify_sessions(flow, cohort)
    :ok = verify_decision(cohort, flow["approvals"])
    :ok = verify_controls(validation, flow)

    IO.puts(
      "Verified totals for 116 local requests, 22 emitted items, 20 decisions and 3 approvals. Target missed."
    )
  end

  defp verify_sessions(flow, cohort) do
    %{
      "kind" => "feedback_review_flow/v1",
      "model" => @model,
      "registration_sha256" => @registration,
      "independent_confirmation" => false,
      "sessions" => sessions,
      "after_cutoff" => 2
    } = flow

    true = flow["cohort_sha256"] == cohort["sha256"]
    earlier = record(Path.join(@previous, "review-flow.json"))
    @registration = earlier["registration_sha256"]
    @model = earlier["model"]
    0 = earlier["cohort_items_from_development"]
    true = Enum.take(sessions, 4) == earlier["sessions"]

    %{"status" => "open", "observed" => 4, "approved" => 0} =
      record(Path.join(@previous, "cohort.json"))

    8 = length(sessions)
    mining = Enum.map(sessions, & &1["mining"])
    [0, 0, 4, 0, 6, 2, 6, 4] = emitted = Enum.map(mining, & &1["items"])
    22 = Enum.sum(emitted)
    18 = Enum.sum(Enum.drop(emitted, -1))
    20 = Enum.sum(emitted) - flow["after_cutoff"]

    [16, 16, 16, 16, 11, 9, 16, 8] =
      requests = Enum.map(sessions, & &1["maintenance"]["requests"])

    108 = coding = Enum.sum(requests)
    8 = reflections = Enum.sum(for row <- mining, do: row["requests"])
    116 = coding + reflections
    116 = flow["model_requests"]

    for {session, n} <- Enum.with_index(sessions, 1) do
      2 = session["external_check_before"]
      true = session["external_check_after"] == if(n in [1, 2], do: 2, else: 0)

      true =
        session["maintenance"]["stop"] == if(n in [1, 2, 4, 7], do: "max_turns", else: "stop")

      1 = session["mining"]["requests"]
      :ok = verify_attempt(n, session["mining"])
    end

    :ok
  end

  # The first timeout was reported as success. Preserve it as a timeout.
  defp verify_attempt(n, %{"outcome" => "timeout", "stop" => "cancelled", "exit_status" => code})
       when n in [1, 2] and code == n - 1, do: :ok

  defp verify_attempt(4, %{"outcome" => "invalid_evidence", "stop" => "stop", "exit_status" => 1}),
       do: :ok

  defp verify_attempt(n, %{"outcome" => "recorded", "stop" => "stop", "exit_status" => 0})
       when n in [3, 5, 6, 7, 8], do: :ok

  defp verify_decision(cohort, approvals) do
    %{
      "kind" => "feedback_cohort/v1",
      "observed" => 20,
      "pending" => 0,
      "remaining" => 0,
      "approved" => approved,
      "median_approved_seconds" => median,
      "independent_confirmation" => false
    } = cohort

    3 = ^approved = length(approvals)
    3 = length(Enum.uniq_by(approvals, & &1["review_sha256"]))
    %{"mechanical" => 2, "environmental" => 1} = Enum.frequencies_by(approvals, & &1["class"])

    reasons = %{
      "incorrect" => 6,
      "scope" => 4,
      "subjective" => 4,
      "duplicate" => 1,
      "unsupported" => 1,
      "unverifiable" => 1
    }

    ^reasons = cohort["rejections"]
    20 = approved + Enum.sum(Map.values(reasons))
    304.126893 = median
    true = median > 0 and median <= 1800
    expected = if approved >= 10 and median <= 1800, do: "passed", else: "missed"
    "missed" = ^expected = cohort["status"]
    :ok
  end

  defp verify_controls(validation, flow) do
    %{
      "kind" => "feedback_cohort_validation/v1",
      "independent_confirmation" => false,
      "challenge" => challenge,
      "control_replays" => replays,
      "separate_check" => %{"model" => @model, "requests" => 8, "verify" => "passed"},
      "total_review_seconds" => 995.058075
    } = validation

    true = validation["flow_sha256"] == flow["sha256"]
    :ok = Contract.verify_digest(challenge, "sha256")
    true = challenge["cohort_sha256"] == flow["cohort_sha256"]

    %{"open_prefixes" => 20, "order_violations_rejected" => 7, "rehashed_receipts_rejected" => 39} =
      challenge

    3 = length(replays)

    for {approval, replay} <- Enum.zip(flow["approvals"], replays) do
      true = Regex.match?(~r/\A[0-9a-f]{64}\z/, approval["review_sha256"])
      true = approval["review_sha256"] == replay["review_sha256"]
      true = approval["regressed_files"] > 0
      true = approval["regressed_files"] <= approval["changed_files"]
      true = approval["changed_files"] < approval["fixture_files"]
      [2, 0, 2] = exits = approval["control_exits"]
      %{"status" => "passed", "exits" => ^exits} = replay["fresh"]
      %{"status" => "passed", "exits" => ^exits} = replay["final"]
      %{"status" => "not_demonstrated", "exits" => [2, 0, 0]} = replay["whitespace"]
    end

    :ok
  end

  defp record(path) do
    data = path |> read() |> JSON.decode!()
    :ok = Contract.verify_digest(data, "sha256")
    data
  end

  defp verify_files do
    files = ~w(README.md cohort.json flow.json validation.json verify.exs)
    expected = Enum.map(files, &(Contract.sha256(read(&1)) <> "  " <> &1))
    ^expected = read("SHA256SUMS") |> String.split("\n", trim: true)
    :ok
  end

  defp read(path), do: File.read!(Path.join(__DIR__, path))
end

FeedbackCohortEvidence.verify()
