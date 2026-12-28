defmodule Lemieux.Learning.Discovery.ProviderTimeoutTest do
  use ExUnit.Case, async: true

  alias Lemieux.Benchmark.Manifest
  alias Lemieux.Learning.Discovery.Digest
  alias Lemieux.Learning.Discovery.Evaluation
  alias Lemieux.Learning.Discovery.Evaluator
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.DiscoveryConfig
  alias LemieuxTest.DiscoveryProfileFixtures, as: Profiles

  @moduletag :tmp_dir

  # One provider shared by every attempt, so its script is a timeline: the
  # first `stalls` requests die mid-stream and the run that gets past them
  # solves the case. `Scripted.requests/1` then counts exactly how many
  # provider calls the lane paid for.
  defp flaky_provider(stalls) do
    Scripted.new(
      List.duplicate(Scripted.stream_timeout(), stalls) ++
        [
          Scripted.tool_call("c1", "write", %{"path" => "result.txt", "content" => "fixed"},
            usage: %{"input_tokens" => 10, "output_tokens" => 5}
          ),
          Scripted.complete("done", usage: %{"input_tokens" => 12, "output_tokens" => 4})
        ]
    )
  end

  defp calls(provider), do: provider |> Scripted.requests() |> length()

  setup %{tmp_dir: tmp_dir} do
    LemieuxTest.Paths.directory!(tmp_dir, "fixture")

    {:ok, manifest} =
      Manifest.from_map(DiscoveryConfig.result_manifest(), tmp_dir)

    plan = plan()

    %{manifest: manifest, plan: plan, candidate: Profiles.seed_candidate(plan)}
  end

  defp run(ctx, provider, opts) do
    Evaluator.run(
      ctx.plan,
      ctx.candidate,
      [
        manifest: ctx.manifest,
        profile: profile(),
        provider: provider,
        case_ids: ["dev-1"],
        sandbox: :not_applicable,
        sessions_dir: Path.join(ctx.tmp_dir, "sessions"),
        benchmark: [workspace_root: Path.join(ctx.tmp_dir, "work")]
      ] ++ opts
    )
  end

  test "the shipped session policy recovers a stalled stream within the same attempt", ctx do
    provider = flaky_provider(1)
    assert {:ok, %{evaluations: [evaluation], incomplete: []}} = run(ctx, provider, [])

    assert calls(provider) == 3
    assert evaluation.objectives["task_success"] == 1.0
    assert evaluation.within_budget
    assert evaluation.completeness["usage"] == "partial"
    refute Evaluation.eligible?(evaluation)
    assert evaluation.observations["retries"] == []
    assert evaluation.observations["provider_retries"]["count"] == 1
    assert evaluation.observations["provider_retries"]["categories"] == %{"timeout" => 1}
    assert evaluation.observations["provider_retries"]["delay_ms"] == 2_000
  end

  test "with session retry disabled a stalled attempt is retried once and retained",
       ctx do
    provider = flaky_provider(1)

    assert {:ok, %{evaluations: [evaluation], incomplete: []}} =
             run(ctx, provider, session: [provider_retry: false])

    # Three provider calls — the stall, then the two turns that solved it —
    # and one recorded attempt: a retry is not a second sample.
    assert calls(provider) == 3
    assert evaluation.observations["attempt"] == 1
    assert evaluation.objectives["task_success"] == 1.0
    assert evaluation.within_budget
    assert Evaluation.eligible?(evaluation)

    assert [discarded] = evaluation.observations["retries"]
    assert discarded["discarded"] == true
    assert discarded["finish_reason"] == ":error"
    assert discarded["provider_error"]["category"] == "timeout"
    assert discarded["provider_retries"]["count"] == 0
    assert discarded["provider_error"]["reason"] =~ "timeout"
    assert is_binary(discarded["session_id"])
  end

  test "a stall that outlives its retry is recorded as unmeasured, never as a wrong answer",
       ctx do
    provider = flaky_provider(2)

    assert {:ok, %{evaluations: [evaluation]}} =
             run(ctx, provider, session: [provider_retry: false])

    # One retry and no more: the lane does not keep paying for a dead stream.
    assert calls(provider) == 2
    assert evaluation.observations["finish_reason"] == ":error"
    assert evaluation.observations["provider_error"]["category"] == "timeout"
    assert [_discarded] = evaluation.observations["retries"]

    # A stalled stream supplies no evidence about the candidate’s quality.
    refute evaluation.within_budget
    refute Evaluation.eligible?(evaluation)
    assert evaluation.objectives["task_success"] == 0.0
  end

  test "the retry can be declined, and then the first failure is what the report keeps", ctx do
    provider = flaky_provider(1)

    assert {:ok, %{evaluations: [evaluation]}} =
             run(ctx, provider, retry_provider_timeouts: false, session: [provider_retry: false])

    assert calls(provider) == 1
    assert evaluation.observations["retries"] == []
    assert evaluation.observations["provider_error"]["category"] == "timeout"
    refute evaluation.within_budget
  end

  test "a wrong answer is not retried and stays the candidate's own failure", ctx do
    provider =
      Scripted.new([
        Scripted.tool_call("c1", "write", %{"path" => "result.txt", "content" => "wrong"},
          usage: %{"input_tokens" => 10, "output_tokens" => 5}
        ),
        Scripted.complete("done", usage: %{"input_tokens" => 1, "output_tokens" => 1})
      ])

    assert {:ok, %{evaluations: [evaluation]}} = run(ctx, provider, [])

    assert calls(provider) == 2
    assert evaluation.observations["retries"] == []
    assert evaluation.observations["provider_error"] == nil
    assert evaluation.observations["finish_reason"] == ":stop"
    assert evaluation.objectives["task_success"] == 0.0
    # Hard evidence about the candidate, unlike the stall above.
    assert evaluation.within_budget
    assert Evaluation.eligible?(evaluation)
  end

  test "the failure digest clusters a stalled stream apart from a failed grader", ctx do
    {:ok, %{evaluations: [stalled], artifacts: artifacts}} =
      run(ctx, flaky_provider(2),
        retry_provider_timeouts: false,
        session: [provider_retry: false]
      )

    digest = Digest.build(ctx.plan, [stalled], artifacts, %{})

    assert [cluster] = digest["clusters"]
    assert cluster["signature"]["cause"] == "provider_timeout"
    assert cluster["case_ids"] == ["dev-1"]
  end

  defp profile, do: LemieuxTest.CodingProfile.quota(4, 512, %{})

  defp plan do
    Profiles.plan("plan-provider-timeout", %{
      "budget" => %{
        "maximum_candidates" => 5,
        "maximum_tokens" => 100_000,
        "maximum_cost_usd" => 10.0,
        "maximum_time_ms" => 600_000,
        "unknown_cost" => "allow"
      }
    })
  end
end
