defmodule LemieuxTest.PairedDiscoveryFixtures do
  @moduledoc false

  import ExUnit.Assertions

  alias Lemieux.Learning.Discovery.{Candidate, Evaluation, Plan}
  alias LemieuxTest.DiscoveryExampleFixtures, as: Examples

  @spec plan() :: Plan.t()
  def plan do
    attrs = Map.put(Examples.plan_attrs(), "development_case_ids", ~w(dev-1 dev-2 dev-3))
    assert {:ok, plan} = Plan.new(attrs)
    plan
  end

  @spec passed(plan :: Plan.t(), candidate :: Candidate.t(), case_id :: String.t()) ::
          Evaluation.t()
  def passed(plan, candidate, case_id),
    do: evaluation(plan, candidate, "#{candidate.id}/#{case_id}", case_id, 1.0, 1.0)

  @spec failed(plan :: Plan.t(), candidate :: Candidate.t(), case_id :: String.t()) ::
          Evaluation.t()
  def failed(plan, candidate, case_id),
    do: evaluation(plan, candidate, "#{candidate.id}/#{case_id}", case_id, 0.0, 1.0)

  @spec evaluation(
          plan :: Plan.t(),
          candidate :: Candidate.t(),
          id :: String.t(),
          case_id :: String.t(),
          quality :: number(),
          cost :: number(),
          opts :: keyword()
        ) :: Evaluation.t()
  def evaluation(plan, candidate, id, case_id, quality, cost, opts \\ []) do
    Examples.evaluation(plan, candidate, id, quality, cost, Keyword.put(opts, :case_id, case_id))
  end
end
