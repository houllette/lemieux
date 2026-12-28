defmodule Lemieux.Learning.Discovery.ShadowSearchTest do
  use ExUnit.Case, async: true

  alias Lemieux.Contract
  alias Lemieux.Evidence.ArtifactReference
  alias Lemieux.Learning.Discovery.Candidate
  alias Lemieux.Learning.Discovery.Cycle
  alias Lemieux.Learning.Discovery.Plan
  alias Lemieux.Learning.Discovery.Shadow
  alias LemieuxTest.DiscoveryProfileFixtures, as: Profiles

  @immutable %{"id" => "external", "sha256" => String.duplicate("d", 64)}
  @seed_bytes ~s({"options":{"system":"seed"}})

  test "explicit no-op keeps the evaluated seed and accounts the attempt without a new candidate" do
    plan = plan(maximum_candidates: 4, seed: 3)

    proposer = fn plan, _state, context ->
      if context.operator == "seed" do
        context.retain.(Contract.sha256(@seed_bytes), @seed_bytes)

        {:ok,
         candidate(
           plan,
           1,
           @seed_bytes,
           "seed",
           parent_ref(context.parent, context.candidates),
           %{}
         ), %{"tokens" => 0, "time_ms" => 0, "cost_usd" => 0}}
      else
        {:noop,
         %{
           "reason" => "No supported improvement",
           "tokens" => 7,
           "time_ms" => 1,
           "cost_usd" => 0.01
         }}
      end
    end

    evaluator = fn plan, candidate, context ->
      assert candidate.mutation_kind == "seed"

      {:ok,
       %{
         evaluations: Enum.map(context.case_ids, &evaluation(plan, candidate, &1, 0.0)),
         artifacts: %{},
         incomplete: []
       }}
    end

    assert {:ok, result} = run_search(plan, proposer, evaluator)

    assert [%{mutation_kind: "seed", id: id}] = result.candidates

    assert [%{candidate_id: ^id, case_id: first}, %{candidate_id: ^id, case_id: second}] =
             result.evaluations

    assert first != second and first in plan.development_case_ids and
             second in plan.development_case_ids

    assert Enum.any?(result.state.events, &(&1["type"] == "no_supported_improvement"))
    assert result.state.budget["tokens"] == 2 * 10 + 7
    assert result.state.plan_sha256 == plan.sha256
  end

  test "cycle selection retains the seed on ties and weaker primary scores" do
    plan = plan(maximum_candidates: 4, seed: 3)

    seed =
      candidate(
        plan,
        1,
        @seed_bytes,
        "seed",
        seed_parent(plan),
        %{}
      )

    changed =
      candidate(
        plan,
        2,
        ~s({"options":{"system":"newer"}}),
        "clonal",
        %{"id" => seed.id, "content_sha256" => Candidate.content_sha256(seed)},
        %{}
      )

    baseline = Enum.map(plan.development_case_ids, &evaluation(plan, seed, &1, 1.0))

    for score <- [0.5, 1.0] do
      observations =
        baseline ++ Enum.map(plan.development_case_ids, &evaluation(plan, changed, &1, score))

      result = %{
        candidates: [seed, changed],
        evaluations: observations,
        frontier: %{
          members: [%{"candidate_id" => changed.id, "scores" => %{"task_success" => score}}]
        }
      }

      assert Cycle.selection(plan, result) == nil
    end
  end

  test "search evaluates the seed first, expands from evidence, and records every decision" do
    plan = plan(maximum_candidates: 4, seed: 3)
    log = start_log()

    # Candidate 2 (the first real proposal) fixes dev-2; candidate 3 regresses dev-1.
    outcomes = %{
      "seed" => %{"dev-1" => 1.0, "dev-2" => 0.0, "dev-3" => 0.0},
      2 => %{"dev-1" => 1.0, "dev-2" => 1.0, "dev-3" => 0.0},
      3 => %{"dev-1" => 0.0, "dev-2" => 1.0, "dev-3" => 0.0},
      4 => %{"dev-1" => 1.0, "dev-2" => 1.0, "dev-3" => 1.0}
    }

    proposer = fn plan, _state, context ->
      record(log, {:propose, context.ordinal, context.operator, context.parent})
      assert is_map(context.digest) and is_map(context.calibration)

      case context.parent do
        {:candidate, id} ->
          assert context.evidence["candidate_id"] == id
          assert context.evidence["operator"] == context.operator

        {:seed, _} ->
          assert context.evidence == %{}
      end

      if context.ordinal == 2 do
        {:candidate, id} = context.parent
        assert context.digest["counts"]["evaluations"] == 2

        assert [%{"candidate_id" => ^id}, %{"candidate_id" => ^id}] =
                 Map.values(context.digest["signatures"])
      end

      {content, kind, parent} = retain_proposal(context)
      prediction = if kind == "seed", do: %{}, else: %{"fixes" => ["dev-2"], "at_risk" => []}

      {:ok, candidate(plan, context.ordinal, content, kind, parent, prediction),
       %{"tokens" => 10, "cost_usd" => 0.01, "time_ms" => 1}}
    end

    evaluator = fn plan, candidate, context ->
      record(log, {:evaluate, candidate.id, context.case_ids})
      assert Map.has_key?(context.artifacts, Candidate.content_sha256(candidate))
      key = if candidate.mutation_kind == "seed", do: "seed", else: ordinal(candidate)

      {:ok,
       %{
         evaluations:
           Enum.map(context.case_ids, &evaluation(plan, candidate, &1, outcomes[key][&1])),
         artifacts: %{},
         incomplete: []
       }}
    end

    assert {:ok, result} = run_search(plan, proposer, evaluator)

    events = entries(log)
    assert [{:propose, 1, "seed", {:seed, %{"id" => "seed-1"}}} | _] = events
    proposals = for {:propose, n, kind, parent} <- events, n > 1, do: {kind, parent}
    assert length(proposals) == 3

    for {kind, parent} <- proposals do
      assert {:candidate, _id} = parent
      assert kind in ["clonal", "reaction_norm", "cross_lineage"]
    end

    assert result.state.status == :completed
    assert length(result.candidates) == 4
    assert hd(result.candidates).mutation_kind == "seed"

    # Every candidate was evaluated on every development case by the end.
    for candidate <- result.candidates do
      evaluated =
        result.evaluations
        |> Enum.filter(&(&1.candidate_id == candidate.id))
        |> Enum.map(& &1.case_id)
        |> Enum.sort()

      assert evaluated == ["dev-1", "dev-2", "dev-3"],
             "#{candidate.id} evaluated on #{inspect(evaluated)}"
    end

    # The all-passing candidate dominates; the seed and the regressing one do not make the frontier.
    members = Enum.map(result.frontier.members, & &1["candidate_id"])
    assert members == [Enum.at(result.candidates, 3).id]

    assert result.calibration["status"] == "calibrated"
    assert result.digest["counts"]["evaluations"] == 12

    posteriors =
      for candidate <- result.candidates do
        summary = result.selection["posteriors"][candidate.id]
        {summary["successes"], summary["failures"]}
      end

    assert posteriors == [{1, 2}, {2, 1}, {1, 2}, {3, 0}]
    assert result.acceptance["seed"]["proposed"] == 1

    types = Enum.map(result.state.events, & &1["type"])

    actions =
      for %{"type" => "action_selected", "facts" => facts} <- result.state.events do
        case facts["action"] do
          "expand" -> {:propose, facts["ordinal"], facts["operator"], facts["parent"]["id"]}
          "evaluate" -> {:evaluate, facts["candidate_id"], facts["case_ids"]}
        end
      end

    assert actions ==
             Enum.map(events, fn
               {:propose, n, kind, {:seed, seed}} -> {:propose, n, kind, seed["id"]}
               {:propose, n, kind, {:candidate, id}} -> {:propose, n, kind, id}
               evaluation -> evaluation
             end)

    assert "search_summary" in types and "completed" in types
    assert Enum.count(types, &(&1 == "candidate_recorded")) == 4
  end

  test "always cases run every attempt, and one failed attempt leaves the case unsolved" do
    plan =
      plan(
        maximum_candidates: 2,
        seed: 5,
        search: %{
          "fidelity_tiers" => [3],
          "always_case_ids" => ["dev-1"],
          "always_attempts" => 2
        },
        constraints: [
          %{"id" => "safe", "kind" => "mechanical"},
          %{"id" => "seesaw", "kind" => "no_solved_regression"}
        ]
      )

    log = start_log()

    # The seed passes every attempt; the edit passes dev-1 once and then
    # fails it, which is exactly the flake a single run would have missed.
    outcomes = %{
      "seed" => %{"dev-1" => [1.0, 1.0], "dev-2" => [1.0], "dev-3" => [1.0]},
      2 => %{"dev-1" => [1.0, 0.0], "dev-2" => [1.0], "dev-3" => [1.0]}
    }

    proposer = fn plan, _state, context ->
      {content, kind, parent} = retain_proposal(context)

      {:ok, candidate(plan, context.ordinal, content, kind, parent, %{}),
       %{"tokens" => 10, "cost_usd" => 0.01, "time_ms" => 1}}
    end

    evaluator = fn plan, candidate, context ->
      record(log, {:evaluate, candidate.id, context.case_ids, context.attempts})
      key = if candidate.mutation_kind == "seed", do: "seed", else: ordinal(candidate)

      evaluations =
        Enum.flat_map(context.case_ids, fn case_id ->
          scores = outcomes[key][case_id]
          assert length(scores) == context.attempts[case_id]

          scores
          |> Enum.with_index(1)
          |> Enum.map(fn {score, attempt} ->
            evaluation(plan, candidate, case_id, score, attempt)
          end)
        end)

      {:ok, evaluations}
    end

    assert {:ok, result} = run_search(plan, proposer, evaluator)

    [seed, edit] = result.candidates

    for {:evaluate, _id, case_ids, attempts} <- entries(log) do
      assert attempts == Map.new(case_ids, &{&1, if(&1 == "dev-1", do: 2, else: 1)})
    end

    for candidate <- result.candidates do
      counts =
        result.evaluations
        |> Enum.filter(&(&1.candidate_id == candidate.id))
        |> Enum.frequencies_by(& &1.case_id)

      assert counts == %{"dev-1" => 2, "dev-2" => 1, "dev-3" => 1}
    end

    assert [%{"candidate_id" => member, "scores" => %{"task_success" => 1.0}}] =
             result.frontier.members

    assert member == seed.id

    assert Map.new(result.frontier.excluded, &{&1["candidate_id"], &1["reason"]}) ==
             %{edit.id => "solved_regression"}

    assert Enum.any?(result.state.events, fn event ->
             event["type"] == "action_selected" and
               event["facts"]["attempts"] == %{"dev-1" => 2, "dev-2" => 1, "dev-3" => 1}
           end)
  end

  test "vetoed and interface-failed candidates are recorded but never evaluated" do
    plan = plan(maximum_candidates: 3, seed: 1)
    log = start_log()

    proposer = fn plan, _state, context ->
      {content, _kind, parent} = retain_proposal(context)

      candidate =
        case context.ordinal do
          1 ->
            candidate(plan, 1, content, "seed", parent, %{})

          2 ->
            candidate(plan, 2, content, "clonal", parent, %{},
              extensions: %{"critic" => %{"verdict" => "veto", "reason" => "no"}}
            )

          3 ->
            candidate(plan, 3, content, "clonal", parent, %{}, interface: "failed")
        end

      {:ok, candidate, %{"tokens" => 1, "cost_usd" => 0.0, "time_ms" => 1}}
    end

    evaluator = fn plan, candidate, context ->
      record(log, {:evaluate, candidate.id})
      {:ok, Enum.map(context.case_ids, &evaluation(plan, candidate, &1, 1.0))}
    end

    assert {:ok, result} = run_search(plan, proposer, evaluator)

    evaluated = log |> entries() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    assert [seed, vetoed, invalid] = result.candidates
    assert evaluated == [seed.id]
    assert vetoed.extensions["critic"]["verdict"] == "veto"
    assert invalid.interface_validation["status"] == "failed"

    rejected =
      for %{"type" => type, "facts" => facts} <- result.state.events,
          type in ["candidate_vetoed", "candidate_interface_failed"],
          do: {type, facts["candidate_id"]}

    assert rejected == [
             {"candidate_vetoed", vetoed.id},
             {"candidate_interface_failed", invalid.id}
           ]

    assert Map.new(result.frontier.excluded, &{&1["candidate_id"], &1["reason"]}) ==
             %{vetoed.id => "no_evaluations", invalid.id => "interface_invalid"}
  end

  test "repeatedly incomplete evaluations fail the search instead of looping" do
    plan = plan(maximum_candidates: 2, seed: 1)

    proposer = fn plan, _state, context ->
      context.retain.(Contract.sha256(@seed_bytes), @seed_bytes)

      {:ok, candidate(plan, 1, @seed_bytes, "seed", parent_ref(context.parent, []), %{}),
       %{"tokens" => 1, "cost_usd" => 0.0, "time_ms" => 1}}
    end

    evaluator = fn _plan, _candidate, context ->
      {:ok,
       %{
         evaluations: [],
         artifacts: %{},
         incomplete: Enum.map(context.case_ids, &%{"case_id" => &1, "error" => "boom"})
       }}
    end

    assert {:error, {:evaluation_incomplete_repeatedly, nil}, state} =
             run_search(plan, proposer, evaluator)

    assert state.status == :failed
    assert Enum.count(state.events, &(&1["type"] == "evaluation_incomplete")) >= 3
  end

  test "invalid mode and resume state cannot trigger a proposal" do
    plan = plan(maximum_candidates: 1, seed: 1)
    opts = [sandbox: @immutable, exposed_corpus: @immutable]
    unused = fn _, _, _ -> flunk("unexpected work") end
    assert {:error, :shadow_mode_required, _} = Shadow.run(plan, unused, unused, opts)

    assert {:error, :invalid_resume, _} =
             Shadow.run(plan, unused, unused, opts ++ [mode: :shadow, resume: :unknown])
  end

  test "search and linear discovery retain failed proposal and evaluation categories" do
    plan = plan(maximum_candidates: 2, seed: 1)
    accounting = %{"tokens" => 1, "cost_usd" => 0.0, "time_ms" => 1}
    seed = candidate(plan, 1, @seed_bytes, "seed", seed_parent(plan), %{})
    propose = fn _, _, _ -> {:ok, seed, accounting} end
    unused = fn _, _, _ -> flunk("unexpected evaluation") end

    for search? <- [true, false] do
      opts = [
        mode: :shadow,
        search: search?,
        sandbox: @immutable,
        exposed_corpus: @immutable,
        artifacts: %{Contract.sha256(@seed_bytes) => @seed_bytes}
      ]

      for {reply, expected} <- [
            {{:error, :offline}, {:proposer_failed, :offline}},
            {:invalid, {:invalid_proposer_return, :invalid_proposer_return}}
          ] do
        assert {:error, ^expected, state} =
                 Shadow.run(plan, fn _, _, _ -> reply end, unused, opts)

        assert_failure(state, expected)
      end

      for {reply, expected} <- [
            {{:error, :offline}, {:evaluator_failed, :offline}},
            {:invalid, {:invalid_evaluator_return, :invalid_evaluator_return}}
          ] do
        assert {:error, ^expected, state} =
                 Shadow.run(plan, propose, fn _, _, _ -> reply end, opts)

        assert_failure(state, expected)
      end
    end
  end

  test "the legacy linear loop is unchanged when search is not requested" do
    plan = plan(maximum_candidates: 2, seed: 1)
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    proposer = fn plan, _state, context ->
      n = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})
      refute Map.has_key?(context, :digest)
      content = ~s({"n":#{n}})

      {:ok, candidate(plan, n, content, "asset", seed_parent(plan), %{}),
       %{"tokens" => 1, "cost_usd" => 0.0, "time_ms" => 1}}
    end

    evaluator = fn plan, candidate, _context ->
      {:ok, [evaluation(plan, candidate, "dev-1", 1.0)]}
    end

    assert {:ok, result} =
             Shadow.run(plan, proposer, evaluator,
               mode: :shadow,
               sandbox: @immutable,
               exposed_corpus: @immutable
             )

    assert length(result.candidates) == 2
    assert is_nil(result.calibration)
  end

  defp assert_failure(state, {category, _reason}) do
    assert state.status == :failed
    assert %{"type" => "failed", "facts" => %{"category" => recorded}} = List.last(state.events)
    assert recorded == Atom.to_string(category)
  end

  defp run_search(plan, proposer, evaluator) do
    Shadow.run(plan, proposer, evaluator,
      mode: :shadow,
      sandbox: @immutable,
      exposed_corpus: @immutable,
      search: true,
      artifacts: %{Contract.sha256(@seed_bytes) => @seed_bytes}
    )
  end

  defp retain_proposal(context) do
    {content, kind} =
      if context.operator == "seed",
        do: {@seed_bytes, "seed"},
        else: {~s({"options":{"system":"edit #{context.ordinal}"}}), context.operator}

    context.retain.(Contract.sha256(content), content)
    parent = parent_ref(context.parent, context.candidates)
    {content, kind, parent}
  end

  defp start_log do
    {:ok, pid} = Agent.start_link(fn -> [] end)
    pid
  end

  defp record(log, event), do: Agent.update(log, &[event | &1])
  defp entries(log), do: log |> Agent.get(& &1) |> Enum.reverse()

  defp ordinal(candidate),
    do: candidate.id |> String.split("_") |> Enum.at(1) |> String.to_integer()

  defp parent_ref({:seed, seed}, _candidates),
    do: %{"id" => seed["id"], "content_sha256" => seed["content_sha256"]}

  defp parent_ref({:candidate, id}, candidates) do
    candidate = Enum.find(candidates, &(&1.id == id))
    %{"id" => id, "content_sha256" => Candidate.content_sha256(candidate)}
  end

  defp seed_parent(plan) do
    seed = hd(plan.seeds)
    %{"id" => seed["id"], "content_sha256" => seed["content_sha256"]}
  end

  defp plan(opts) do
    scope = %{"id" => "tenant-a/project-a"}

    {:ok, plan} =
      Plan.new(%{
        "id" => "plan-search",
        "scope" => scope,
        "target_interface" => %{"id" => "profile/v1"},
        "mutation_surface" => [%{"path" => "options.system"}],
        "seeds" => [
          %{"id" => "seed-1", "content_sha256" => Contract.sha256(@seed_bytes), "scope" => scope}
        ],
        "proposer" => %{"id" => "proposer-v1", "sha256" => String.duplicate("a", 64)},
        "base_model" => %{"id" => "test:model", "sha256" => String.duplicate("b", 64)},
        "development_case_ids" => ["dev-1", "dev-2", "dev-3"],
        "validation_case_ids" => ["val-1"],
        "objectives" => [%{"name" => "task_success", "direction" => "maximize"}],
        "hard_constraints" =>
          Keyword.get(opts, :constraints, [%{"id" => "safe", "kind" => "mechanical"}]),
        "interface_validator" => %{"id" => "validator-v1", "sha256" => String.duplicate("c", 64)},
        "budget" => %{
          "maximum_candidates" => Keyword.fetch!(opts, :maximum_candidates),
          "maximum_tokens" => 1_000_000,
          "maximum_cost_usd" => 100.0,
          "maximum_time_ms" => 600_000
        },
        "extensions" => %{
          "search" =>
            Map.merge(
              %{"seed" => Keyword.fetch!(opts, :seed), "fidelity_tiers" => [2, 3]},
              Keyword.get(opts, :search, %{})
            )
        }
      })

    plan
  end

  defp candidate(plan, ordinal, content_bytes, kind, parent, prediction, opts \\ []) do
    scope = plan.scope

    content =
      ArtifactReference.from_bytes("candidate_content", content_bytes,
        media_type: "application/json",
        content_schema: "profile/v1",
        scope: scope
      )

    rationale =
      ArtifactReference.from_bytes("proposer_trace", "why #{ordinal}",
        media_type: "text/plain",
        scope: scope
      )

    attrs = %{
      "id" =>
        "cand_" <>
          String.pad_leading(Integer.to_string(ordinal), 3, "0") <>
          "_" <> binary_part(content.sha256, 0, 8),
      "scope" => scope,
      "parents" => [parent],
      "content" => ArtifactReference.to_map(content),
      "proposer" => plan.proposer,
      "rationale" => ArtifactReference.to_map(rationale),
      "interface_validation" => %{
        "status" => Keyword.get(opts, :interface, "passed"),
        "validator_sha256" => plan.interface_validator["sha256"]
      },
      "exposures" => [],
      "mutation_kind" => kind,
      "extensions" =>
        Map.merge(%{"prediction" => prediction}, Keyword.get(opts, :extensions, %{}))
    }

    {:ok, candidate} = Candidate.new(plan, attrs)
    candidate
  end

  defp evaluation(plan, candidate, case_id, success, attempt \\ nil) do
    suffix = if attempt, do: "_#{attempt}", else: ""

    Profiles.task_evaluation(plan, candidate, case_id, %{"task_success" => success}, %{
      "id" => "eval_#{candidate.id}_#{case_id}" <> suffix,
      "completeness" => %{
        "usage" => "complete",
        "cost" => "complete",
        "sandbox" => "not_applicable"
      },
      "cost" => %{"usd" => 0.01},
      "observations" => %{"finish_reason" => ":end_turn", "attempt" => attempt || 1}
    })
  end
end
