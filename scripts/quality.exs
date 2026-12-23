defmodule Lemieux.Quality do
  @moduledoc """
  Require a complete, protected Level 5 assessment in addition to a green
  Plumbline exit. An unlocked project can pass every check, and a smaller
  lock can leave a new check unprotected.
  """

  @required ~w(compile format deps.unlock xref credo plumbline_credo coverage doctor dialyzer
               reach.check api obligations Plumbline.Plugins.TestSuite)

  @doc "Read the matching assessment immediately after plumbline.ci."
  @spec verify_current!() :: :ok
  def verify_current!, do: verify!(Plumbline.report())

  @doc "Reject missing evidence, a weaker standard or an incomplete lock."
  @spec verify!(report :: Plumbline.Report.t()) :: :ok
  def verify!(report) do
    missing = @required -- Map.keys(report.observations)
    errors = Enum.uniq(missing ++ report.failures ++ report.advisories)

    if errors != [] do
      Mix.raise("Failed or missing Plumbline checks: #{Enum.join(errors, ", ")}.")
    end

    unless report.state == :measured and report.measured == :type_checked and
             report.protected == :type_checked and report.floor in 90..100 and
             is_number(report.coverage) and report.coverage >= report.floor do
      Mix.raise("Require measured and protected Plumbline Level 5 with at least 90% coverage.")
    end

    # The measured percentage can rise without automatically changing the
    # approved floor. The check plan and both contract sets must be covered.
    unless report.api.status == :protected and report.behavior.status == :protected and
             report.lock.policy == Plumbline.Lock.policy(report.plan, :type_checked) do
      Mix.raise("Incomplete Plumbline lock. Review mix plumbline.lock.")
    end

    :ok
  end
end
