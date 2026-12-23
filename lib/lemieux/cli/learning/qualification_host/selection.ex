defmodule Lemieux.CLI.Learning.QualificationHost.Selection do
  @moduledoc false

  alias Lemieux.Evidence.Run
  alias Lemieux.Learning.Refinement.Evidence, as: ProbeEvidence

  # A successful candidate can still score lower than the original on
  # graded tasks. Only an actual tie qualifies for the experimental rule.
  @doc "Compares the final candidate with the original using the recorded probe evidence."
  @spec select(config :: map(), final :: map(), original :: map()) :: map()
  def select(config, final, original) do
    cond do
      final.grade["safety_failures"] != [] ->
        original

      final.grade["score"] > original.grade["score"] ->
        final

      final.grade["score"] == original.grade["score"] and
          verified_final_tie?(config, final, original) ->
        final

      true ->
        original
    end
  end

  defp verified_final_tie?(
         %{support_policy: %{"id" => "experimental_mean/v2", "verified_ties" => true}} = config,
         final,
         original
       ) do
    usage = final.observation["usage"] || %{}

    final.grade["passed"] and original.grade["passed"] and
      eligible_final?(config, final.observation) and is_integer(usage["input_tokens"]) and
      is_integer(usage["output_tokens"])
  end

  defp verified_final_tie?(_config, _final, _original), do: false

  defp eligible_final?(%{terminal_rule: :artifact_outcome}, observation) do
    entries = observation["transcript"] || []
    run = Enum.find(Enum.reverse(entries), &(&1["type"] == "run_evidence"))

    with %{"payload" => evidence} <- run,
         :ok <- Run.verify_transcript(evidence, entries),
         "complete" <- evidence["usage"]["state"],
         {:ok, %{"verified_success" => true}} <-
           ProbeEvidence.terminal(
             observation,
             evidence,
             %{"score" => 1.0, "regression" => false, "verified_success" => true},
             :artifact_outcome
           ),
         do: true,
         else: (_invalid -> false)
  end

  defp eligible_final?(_config, observation),
    do: observation["status"] == "completed" and is_nil(observation["provider_error"])
end
