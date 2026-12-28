defmodule Lemieux.Learning.Discovery.PolicyTest do
  use ExUnit.Case, async: true

  alias Lemieux.Learning.Discovery.Policy
  alias LemieuxTest.DiscoveryProfileFixtures, as: Profiles

  test "defaults resolve the first maximized objective and one full tier" do
    plan = plan(%{})
    policy = Policy.read(plan)

    assert policy["success_objective"] == "quality"
    assert policy["success_threshold"] == 1.0
    assert policy["fidelity_tiers"] == [3]
    assert policy["clade"] == true
  end

  test "plan extensions and caller overrides layer over the defaults" do
    plan =
      plan(%{
        "extensions" => %{
          "search" => %{
            "success_objective" => "cost",
            "fidelity_tiers" => [1, 9, 2, 0, -4],
            "seed" => 7
          }
        }
      })

    policy = Policy.read(plan, %{"seed" => 11})

    assert policy["success_objective"] == "cost"
    assert policy["fidelity_tiers"] == [1, 2, 3]
    assert policy["seed"] == 11
    assert policy["widening_alpha"] == 0.5
  end

  test "success is a threshold on the declared objective, never a blend" do
    plan = plan(%{})
    policy = Policy.read(plan)

    full = Profiles.evaluation_stub(plan, %{"quality" => 1.0, "cost" => 9.0})
    half = Profiles.evaluation_stub(plan, %{"quality" => 0.5, "cost" => 0.0})
    assert Policy.success?(full, policy)
    refute Policy.success?(half, policy)

    lower = Policy.read(plan, %{"success_threshold" => 0.5})
    assert Policy.success?(half, lower)
  end

  test "a passing objective is not a success when the hard evidence is invalid" do
    plan = plan(%{})
    policy = Policy.read(plan)
    passing = Profiles.evaluation_stub(plan, %{"quality" => 1.0, "cost" => 0.0})

    unsafe = %{
      passing
      | safety: %{"passed" => false, "failures" => ["changed_path_outside_allowlist:x"]}
    }

    refute Policy.success?(unsafe, policy)
    refute Policy.success?(%{passing | terminal: false}, policy)
    refute Policy.success?(%{passing | within_budget: false}, policy)
    assert Policy.success?(passing, policy)
  end

  test "attempts default to one and always cases inherit the configured count" do
    policy = Policy.read(plan(%{}))

    assert policy["attempts"] == 1
    assert %{"always_attempts" => nil} = policy
    assert Policy.attempts(policy, "dev-1") == 1

    search = %{"always_case_ids" => ["dev-2"], "attempts" => 2}
    inherited = Policy.read(plan(%{"extensions" => %{"search" => search}}))
    assert %{"always_attempts" => nil, "always_case_ids" => ["dev-2"]} = inherited
    assert Policy.attempts(inherited, "dev-2") == 2
  end

  test "always cases run their own attempt count and every other case the plan's" do
    plan =
      plan(%{
        "extensions" => %{
          "search" => %{"always_case_ids" => ["dev-2"], "always_attempts" => 3, "attempts" => 2}
        }
      })

    policy = Policy.read(plan)
    assert Policy.attempts(policy, "dev-2") == 3
    assert Policy.attempts(policy, "dev-1") == 2

    only_always = Policy.read(plan, %{"attempts" => 1, "always_attempts" => 2})
    assert Policy.attempts(only_always, "dev-2") == 2
    assert Policy.attempts(only_always, "dev-1") == 1
  end

  test "attempt counts below one or not integers are rejected in favour of the default" do
    plan = plan(%{"extensions" => %{"search" => %{"always_case_ids" => ["dev-2"]}}})

    for invalid <- [0, -1, 1.5, "2", nil] do
      policy = Policy.read(plan, %{"attempts" => invalid, "always_attempts" => invalid})

      assert policy["attempts"] == 1
      assert %{"always_attempts" => nil} = policy
      assert Policy.attempts(policy, "dev-2") == 1
      assert Policy.attempts(policy, "dev-1") == 1
    end
  end

  defp plan(overrides) do
    profile = %{
      "development_case_ids" => ["dev-1", "dev-2", "dev-3"],
      "objectives" => [
        %{"name" => "cost", "direction" => "minimize"},
        %{"name" => "quality", "direction" => "maximize"}
      ]
    }

    Profiles.plan("plan-policy", Map.merge(profile, overrides))
  end
end
