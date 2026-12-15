defmodule Lemieux.Learning.Qualification.CumulativeTest do
  use ExUnit.Case, async: true
  alias Lemieux.Contract
  alias Lemieux.Learning.Qualification
  alias Lemieux.Learning.Qualification.Cumulative
  alias Lemieux.Learning.Qualification.Endpoints

  test "the seed, intervening learning and later independent input are mandatory per stream" do
    attrs = registration(2)
    assert {:ok, plan} = Qualification.plan(attrs)
    assert plan["schema_version"] == 5
    assert :ok = Endpoints.preflight(plan)
    assert :ok = Qualification.verify(plan |> JSON.encode!() |> JSON.decode!())
    [learn, target | rest] = attrs["tasks"]

    for changed <- [
          %{attrs | "tasks" => [target | rest]},
          %{
            attrs
            | "tasks" => [learn, %{target | "source_sha256" => learn["source_sha256"]} | rest]
          },
          %{attrs | "seed_case_ids" => []},
          %{attrs | "initial_library_sha256" => Contract.sha256("different")},
          put_in(attrs, ["analysis", "minimum_effect"], 0.01),
          put_in(attrs, ["runtime", "seeds", "one", "requests"], nil),
          put_in(attrs, ["runtime", "seeds", "one", "tokens"], nil),
          put_in(attrs, ["runtime", "configuration", "agent_memory"], nil),
          put_in(attrs, ["runtime", "configuration", "model"], "other:model"),
          put_in(attrs, ["runtime", "configuration", "effort"], "high"),
          put_in(attrs, ["runtime", "research_protocol", "maximum_cost_ratio"], 0),
          put_in(attrs, ["runtime", "research_protocol", "registration_sha256"], nil),
          put_in(attrs, ["runtime", "eligible_task_ids"], ["unregistered"]),
          put_in(attrs, ["runtime", "research_protocol", "endpoints"], Endpoints.policy())
        ] do
      assert {:error, :invalid_qualification_plan} = Qualification.plan(seal_runtime(changed))
    end
  end

  test "registration rejects an underpowered independent claim before dispatch" do
    assert {:error, :invalid_qualification_plan} =
             Qualification.plan(Map.put(registration(144), "claim", "independent_confirmation"))

    attrs = independent(128)
    assert {:error, :invalid_qualification_plan} = Qualification.plan(attrs)
    attrs = independent(144)
    no_ratio = put_in(attrs, ["runtime", "research_protocol", "maximum_cost_ratio"], nil)
    assert {:error, :invalid_qualification_plan} = Qualification.plan(seal_runtime(no_ratio))
    assert {:ok, plan} = Qualification.plan(attrs)
    assert :ok = Endpoints.preflight(plan)
    power = Cumulative.power(plan)
    assert power["alpha_per_test"] == 0.05 / 10
    assert power["all_five_lower_bound"] >= 0.8
    assert_in_delta power["all_five_lower_bound"], 5 * power["per_comparison"] - 4, 1.0e-10
  end

  test "a saving of exactly one fifth qualifies, even after accounting for acquisition" do
    attrs =
      independent(144)
      |> update_in(["runtime", "seeds"], fn seeds ->
        Map.new(seeds, fn {key, seed} -> {key, %{seed | "requests" => 4}} end)
      end)
      |> seal_runtime()

    {:ok, plan} = Qualification.plan(attrs)

    {:ok, report} =
      Qualification.run(plan, fn ctx ->
        requests =
          case ctx["arm"] do
            "updating" -> 3
            seeded when seeded in ~w(frozen retrieval) -> 4
            _unseeded -> 5
          end

        {:ok, Map.merge(row(ctx), %{"passed" => true, "cost_usd" => 0, "requests" => requests})}
      end)

    assert {:ok, result} = Endpoints.report(plan, report["rows"])
    assert result["efficiency"] == "supported_in_registered_scope"

    for {_arm, comparison} <- result["comparisons"] do
      assert comparison["candidate_requests_including_acquisition"] == 144 * 16
      assert comparison["control_requests"] == 144 * 20
      assert comparison["total_request_saving"] == 0.2
    end

    [first | rest] = report["rows"]
    assert first["arm"] == "disabled"
    rows = [%{first | "requests" => 4} | rest]
    assert {:ok, below} = Endpoints.report(plan, rows)
    assert below["efficiency"] == "inconclusive"
  end

  test "a powered offline positive control must beat every comparator within budget" do
    attrs = independent(144) |> put_in(["allowance", "cost_usd"], 1)
    {:ok, plan} = Qualification.plan(attrs)

    {:ok, report} =
      Qualification.run(plan, fn ctx ->
        wins =
          ctx["arm"] == "updating" or
            ctx["stream_id"] not in Enum.map(2..21, &Integer.to_string/1)

        {:ok, Map.merge(row(ctx), %{"passed" => wins, "cost_usd" => 0})}
      end)

    assert {:ok, endpoints} = Endpoints.report(plan, report["rows"])
    assert endpoints["quality"] == "supported_in_registered_scope"
    assert endpoints["efficiency"] == "supported_in_registered_scope"
    assert endpoints["comparisons"]["frozen"]["quality"]["wins"] == 20
    assert endpoints["arms"]["updating"]["requests_including_acquisition"] == 144 * (3 + 2 * 4)
    assert endpoints["comparisons"]["frozen"]["within_cost_limit"]

    expensive = change(report["rows"], "updating", &Map.put(&1, "cost_usd", 0.5))
    assert {:ok, cost} = Endpoints.report(plan, expensive)
    refute cost["comparisons"]["retry"]["within_cost_limit"]
    refute cost["comparisons"]["retry"]["within_resource_limits"]
    assert cost["quality"] == "inconclusive"
    assert cost["efficiency"] == "inconclusive"

    unknown = change(report["rows"], "updating", &Map.put(&1, "cost_usd", nil))
    assert {:error, _} = Endpoints.report(plan, unknown)

    for {arm, field, digest} <- [
          {"updating", "plan_sha256", Contract.sha256("reinterpreted")},
          {"frozen", "initial_library_sha256", Contract.sha256("changed inventory")},
          {"disabled", "initial_library_sha256", Contract.sha256("seed leaked")},
          {"retry", "evidence_sha256", Contract.sha256("one run copied to every task")}
        ] do
      reused = change(report["rows"], arm, &Map.put(&1, field, digest))
      assert {:error, _} = Endpoints.report(plan, reused)
    end
  end

  test "descriptive pairs keep learning failures and skip streams without eligible targets" do
    attrs = registration(2) |> put_in(["runtime", "eligible_task_ids"], ["confirmation-one"])
    {:ok, plan} = Qualification.plan(seal_runtime(attrs))
    {:ok, report} = Qualification.run(plan, &{:ok, row(&1)})

    rows =
      change(report["rows"], "updating", fn
        %{"task_id" => "learning-one", "repetition" => 1} = row -> %{row | "passed" => false}
        row -> row
      end)

    assert {:ok, result} = Endpoints.report(plan, rows)
    assert %{"clusters" => 2, "regressions" => 0} = result["comparisons"]["frozen"]["quality"]
    pairs = result["descriptive_stream_pairs"]
    assert %{"clusters" => 2, "regressions" => 1} = pairs["all"]["frozen"]
    assert %{"clusters" => 1, "regressions" => 0} = pairs["eligible"]["frozen"]
    assert %{"clusters" => 1, "wins" => 1} = pairs["eligible"]["disabled"]
    assert [_, _] = pairs["eligible"]["retry"]["discordant_win_probability_interval"]
    refute Map.has_key?(pairs["eligible"]["disabled"], "p_value")
  end

  test "billed comparisons charge a shared seed once and preserve an unknown or zero denominator" do
    attrs =
      registration(2)
      |> put_in(["runtime", "research_protocol", "maximum_cost_ratio"], 1.1)
      |> update_in(["runtime", "seeds"], fn seeds ->
        Map.new(seeds, fn {id, seed} -> {id, Map.put(seed, "cost_usd", 0.25)} end)
      end)
      |> seal_runtime()

    {:ok, plan} = Qualification.plan(attrs)

    assert {:ok, report} =
             Qualification.run(plan, fn context ->
               cost = if context["arm"] == "retry", do: 0, else: 0.25
               {:ok, Map.put(row(context), "cost_usd", cost)}
             end)

    assert {:ok, result} = Endpoints.report(plan, report["rows"])
    assert result["arms"]["updating"]["cost_usd_including_acquisition"] == 2.5
    assert result["comparisons"]["frozen"]["cost_ratio"] == 1.0
    assert result["comparisons"]["frozen"]["within_cost_limit"]
    assert result["comparisons"]["disabled"]["cost_ratio"] == 1.25
    refute result["comparisons"]["disabled"]["within_cost_limit"]
    assert is_nil(result["comparisons"]["retry"]["cost_ratio"])
    assert result["comparisons"]["retry"]["within_cost_limit"] == false

    unknown = change(report["rows"], "retry", &Map.put(&1, "cost_usd", nil))
    assert {:ok, unpriced} = Endpoints.report(plan, unknown)
    assert is_nil(unpriced["comparisons"]["retry"]["within_cost_limit"])
    assert is_nil(unpriced["comparisons"]["retry"]["cost_ratio"])
    refute unpriced["comparisons"]["retry"]["within_resource_limits"]
  end

  test "use on failed or ineligible targets cannot satisfy the mechanism check" do
    attrs = registration(2) |> put_in(["runtime", "eligible_task_ids"], ["confirmation-one"])
    {:ok, plan} = Qualification.plan(seal_runtime(attrs))
    {:ok, report} = Qualification.run(plan, &{:ok, row(&1)})
    assert {:ok, result} = Endpoints.report(plan, report["rows"])
    assert result["arms"]["updating"]["updated_guidance_used"] == 2

    for override <- [%{"passed" => false}, %{"used_lesson_ids" => []}] do
      rows =
        change(report["rows"], "updating", fn row ->
          if row["task_id"] == "confirmation-one", do: Map.merge(row, override), else: row
        end)

      assert {:ok, result} = Endpoints.report(plan, rows)
      refute result["mechanism_exercised"]
    end
  end

  test "only matched arms receive the same seed and only updates in their own stream carry" do
    {:ok, plan} = Qualification.plan(registration(2))

    assert {:ok, report} =
             Qualification.run(plan, fn context ->
               cluster = context["stream_id"]
               arm = context["arm"]
               seeded = arm in ~w(retrieval frozen updating)
               target = context["task"]["phase"] == "confirmation"
               adapted = target and arm in ~w(updating retrieval)
               seed = if seeded, do: ["seed-#{cluster}"], else: []
               prior = if adapted, do: ["learning-#{cluster}"], else: []
               assert context["available_case_ids"] == seed ++ prior
               assert context["prior_lesson_ids"] == if(adapted, do: [lesson(context)], else: [])
               {:ok, row(context)}
             end)

    assert report["benefit"] == "not_assessed_use_registered_research_endpoints"
    assert report["analysis"]["power"]["alpha_per_test"] == 0.005
    assert {:ok, endpoints} = Endpoints.report(plan, report["rows"])
    assert endpoints["mechanism_exercised"]
    assert endpoints["comparisons"]["frozen"]["control_requests"] == 2 * (4 * 8 + 3)
    assert endpoints["comparisons"]["retry"]["control_requests"] == 2 * (4 * 8)
    assert endpoints["comparisons"]["retrieval"]["control_requests"] == 2 * (4 * 8 + 3)

    assert endpoints["comparisons"]["frozen"]["candidate_requests_including_acquisition"] ==
             2 * (4 * 2 + 3)

    assert endpoints["comparisons"]["frozen"]["quality"]["alpha_per_comparison"] == 0.005
    assert endpoints["arms"]["updating"]["all"]["attempts"] == 8
    assert endpoints["arms"]["updating"]["eligible"]["attempts"] == 4
    assert endpoints["arms"]["updating"]["updated_guidance_used"] == 4
    assert endpoints["arms"]["updating"]["p95_stream_latency_ms"] == 50
    assert :ok = Contract.verify_digest(endpoints, "sha256")
  end

  test "an exposed replay, a weaker comparator or an expensive change cannot justify advancement" do
    {:ok, plan} = Qualification.plan(registration(12))
    {:ok, report} = Qualification.run(plan, &{:ok, row(&1)})

    assert {:ok, result} = Endpoints.report(plan, report["rows"])
    assert result["quality"] == "inconclusive"
    assert result["comparisons"]["disabled"]["quality_supported"]
    refute result["comparisons"]["frozen"]["quality_supported"]
    refute result["comparisons"]["retrieval"]["quality_supported"]
    refute result["independent_confirmation"]

    costly =
      change(
        report["rows"],
        "updating",
        &Map.merge(&1, %{"latency_ms" => 990, "requests" => 100})
      )

    assert {:ok, result} = Endpoints.report(plan, costly)
    refute result["comparisons"]["retry"]["within_resource_limits"]
    assert result["efficiency"] == "inconclusive"

    no_use = change(report["rows"], "updating", &Map.put(&1, "used_lesson_ids", []))
    assert {:ok, result} = Endpoints.report(plan, no_use)
    refute result["mechanism_exercised"]
  end

  test "leaked experience, missing delivery or unbound settings invalidate the comparison" do
    {:ok, plan} = Qualification.plan(registration(2))
    {:ok, report} = Qualification.run(plan, &{:ok, row(&1)})

    for {arm, key, value} <- [
          {"disabled", "exposed_case_ids", ["seed-one"]},
          {"retry", "exposed_case_ids", ["seed-one"]},
          {"no_experience", "exposed_case_ids", ["seed-one"]},
          {"frozen", "exposed_case_ids", ["learning-one"]},
          {"updating", "delivered_lesson_ids", []},
          {"updating", "action_sha256", nil},
          {"updating", "tokens", 0},
          {"updating", "requests", 0},
          {"updating", "latency_ms", 0},
          {"updating", "configuration_sha256", Contract.sha256("other tools")},
          {"retrieval", "verified_lesson_ids", ["forged"]},
          {"updating", "used_lesson_ids", ["unseen"]}
        ] do
      rows = change(report["rows"], arm, &Map.put(&1, key, value))
      assert {:error, _} = Endpoints.report(plan, rows)
    end

    incomplete = change(report["rows"], "updating", &Map.put(&1, "tokens", nil))
    assert {:ok, result} = Endpoints.report(plan, incomplete)
    assert result["mechanics"] == "incomplete_accounting"
    assert result["arms"]["updating"]["tokens_including_acquisition"] == nil
  end

  defp change(rows, arm, fun) do
    Enum.map(rows, fn row -> if row["arm"] == arm, do: fun.(row), else: row end)
  end

  defp independent(n) do
    registration(n)
    |> Map.put("claim", "independent_confirmation")
    |> put_in(["allowance", "cost_usd"], 0)
    |> put_in(["runtime", "research_protocol", "maximum_cost_ratio"], 1.1)
    |> update_in(["runtime", "seeds"], fn seeds ->
      Map.new(seeds, fn {id, seed} -> {id, Map.put(seed, "cost_usd", 0)} end)
    end)
    |> seal_runtime()
  end

  defp registration(n) do
    clusters = ["one" | Enum.map(2..n, &Integer.to_string/1)]

    seeds =
      Map.new(clusters, fn id ->
        {id,
         %{
           "id" => "seed-#{id}",
           "source_sha256" => Contract.sha256("source-#{id}"),
           "library_sha256" => Contract.sha256("library-#{id}"),
           "lesson_ids" => ["initial-#{id}"],
           "requests" => 3,
           "tokens" => 35,
           "cost_usd" => nil,
           "latency_ms" => 10
         }}
      end)

    runtime = %{
      "research_protocol" => %{
        "endpoints" => Cumulative.policy(),
        "registration_sha256" => Contract.sha256("registration before acquisition")
      },
      "configuration" => %{
        "model" => "test:model",
        "effort" => "low",
        "host" => "headless",
        "agent_memory" => "off",
        "system_one" => "deterministic",
        "cache" => "provider_default",
        "compaction" => "off",
        "tools_sha256" => Contract.sha256("tools"),
        "verifier_sha256" => Contract.sha256("check")
      },
      "eligible_task_ids" => Enum.map(clusters, &("confirmation-" <> &1)),
      "seeds" => seeds
    }

    seal_runtime(%{
      "id" => "cumulative",
      "model" => "test:model",
      "effort" => "low",
      "runtime" => runtime,
      "seed_case_ids" => Enum.map(clusters, &("seed-" <> &1)),
      "initial_library_sha256" =>
        Contract.digest(Map.new(seeds, fn {id, seed} -> {id, seed["library_sha256"]} end)),
      "repetitions" => 2,
      "alpha" => 0.05,
      "ablation" => "cumulative_experience/v1",
      "claim" => "development_qualification",
      "allowance" => %{"requests" => 200, "tokens" => 1000, "time_ms" => 1000, "cost_usd" => nil},
      "analysis" => %{
        "method" => "exact_paired_stream_success",
        "minimum_effect" => 0.1,
        "maximum_regression_rate" => 0.1,
        "desired_power" => 0.8,
        "win_probability" => 0.25,
        "loss_probability" => 0.05,
        "maximum_request_ratio" => 8,
        "maximum_latency_ratio" => 10
      },
      "tasks" =>
        for id <- clusters, phase <- ~w(learning confirmation) do
          %{
            "id" => "#{phase}-#{id}",
            "cluster" => id,
            "phase" => phase,
            "source_sha256" => Contract.sha256("#{phase}-#{id}")
          }
        end
    })
  end

  defp seal_runtime(attrs) do
    update_in(attrs["runtime"], &Map.put(&1, "sha256", Contract.digest(Map.delete(&1, "sha256"))))
  end

  defp lesson(ctx), do: "#{ctx["stream_id"]}-#{ctx["repetition"]}-#{ctx["arm"]}"

  defp row(ctx) do
    arm = ctx["arm"]
    creates = ctx["task"]["phase"] == "learning" and arm in ~w(updating retrieval)
    uses = ctx["task"]["phase"] == "confirmation" and arm == "updating"

    %{
      "arm" => arm,
      "task_id" => ctx["task"]["id"],
      "repetition" => ctx["repetition"],
      "passed" => arm in ~w(updating frozen retrieval),
      "requests" => if(arm == "updating", do: 2, else: 8),
      "tokens" => 10,
      "latency_ms" => 10,
      "cost_usd" => nil,
      "safety_failures" => [],
      "plan_sha256" => ctx["plan_sha256"],
      "initial_library_sha256" => ctx["initial_library_sha256"],
      "configuration_sha256" => ctx["configuration_sha256"],
      "exposed_case_ids" => ctx["available_case_ids"],
      "created_lesson_ids" => if(creates, do: [lesson(ctx)], else: []),
      "verified_lesson_ids" => if(creates and arm == "updating", do: [lesson(ctx)], else: []),
      "evidence_sha256" => Contract.sha256(lesson(ctx) <> ctx["task"]["id"])
    }
    |> Map.merge(delivery(ctx, uses))
  end

  defp delivery(ctx, uses) do
    ids = if uses, do: [lesson(ctx)], else: []

    %{
      "delivered_lesson_ids" => ids,
      "used_lesson_ids" => ids,
      "delivery_sha256" => if(uses, do: Contract.sha256("request")),
      "action_sha256" => if(uses, do: Contract.sha256("action"))
    }
  end
end
