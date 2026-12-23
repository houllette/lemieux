defmodule Lemieux.CLI.ProjectMemory.Explanation do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.Capture

  @outcomes ~w(selected reused already_visible withheld visible ambiguous conflict unsupported review
               miss timeout over_budget unauthorized unavailable not_found invalid_query capture_pending
               retry_withheld source_transformed stale disabled skipped not_requested unqualified)
  @lookups ~w(proposed skipped timeout disabled indexing incompatible unavailable conflict ambiguous
              stale sensitive miss)
  @search "Use /agent-memory search project QUERY to compare matching records."

  # The caller supplies Receipt.latest/1, which checks the final request.
  # A proposal stored before a later hook changed the request must never
  # contribute bytes, attribution or a suggestion here. Only return public
  # categories and bounded references, even for an imported transcript.
  @doc "Explains the evidence and outcome of a memory search receipt."
  @spec report(receipt :: map() | nil) :: map()
  def report(nil), do: report(%{"outcome" => "not_requested"})

  def report(receipt) do
    outcome = if receipt["outcome"] in @outcomes, do: receipt["outcome"], else: "unavailable"
    delivered = receipt["delivered"] == true and outcome in ~w(selected reused already_visible)
    semantic = if receipt["semantic"] in @lookups, do: receipt["semantic"]

    bytes =
      if delivered and is_integer(receipt["added_bytes"]),
        do: max(0, receipt["added_bytes"]),
        else: 0

    sources = if delivered, do: Enum.map(receipt["sources"], &source/1), else: []

    message =
      if delivered do
        delivered(receipt, sources, bytes)
      else
        withheld(outcome, semantic)
      end

    %{
      "why" => message,
      "outcome" => outcome,
      "delivered" => delivered,
      "added_bytes" => bytes,
      "sources" => sources,
      "support" => support(delivered, receipt["support"]),
      "semantic" => semantic
    }
  end

  defp support(true, value) when value in ~w(exact words alias corroborated), do: value
  defp support(_, _), do: nil

  defp source(row) do
    key = if row["episode_id"], do: "@" <> id(row["episode_id"]), else: id(row["key"])
    %{"key" => key, "entry_id" => id(row["entry_id"]), "session_id" => id(row["session_id"])}
  end

  defp id("operator:" <> _), do: "operator"

  defp id(value) when is_binary(value) and byte_size(value) in 1..128 do
    if String.valid?(value) and Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z/, value) and
         not Capture.sensitive?(value), do: value, else: "hidden"
  end

  defp id(_), do: "hidden"

  defp delivered(receipt, sources, bytes) do
    reason =
      cond do
        receipt["support"] == "corroborated" -> "Local match confirmed by the quoted detail"
        receipt["reason"] == "active_task" -> "Matched the current task"
        true -> "Requested keys"
      end

    action =
      case receipt["outcome"] do
        "already_visible" -> "Already present"
        "reused" -> "Delivered on retry"
        _ -> "Delivered"
      end

    refs =
      Enum.map_join(sources, "\n", fn row ->
        "#{row["key"]} · #{row["session_id"]} · entry #{row["entry_id"]}"
      end)

    "#{action} · #{reason} · #{route(receipt)} · #{bytes} bytes added\n#{refs}"
  end

  defp route(%{"via" => "graph"}), do: "relationship lookup"
  defp route(%{"via" => "episode"}), do: "project history"
  defp route(%{"via" => "project"}), do: "project key"
  defp route(%{"reason" => "explicit_keys"}), do: "requested memory"
  defp route(_), do: "session memory"

  defp withheld("not_requested", _), do: "No recall attempted. No evidence added (0 bytes)."
  defp withheld("visible", _), do: "The matching decision is already visible (0 bytes added)."

  defp withheld(outcome, semantic) do
    Enum.join(["No evidence added (#{outcome}, 0 bytes)." | details(outcome, semantic)], " ")
  end

  defp details(outcome, _) when outcome in ~w(unauthorized disabled),
    do: ["Check project access and /agent-memory status project."]

  defp details("unqualified", _), do: ["This input was ineligible for automatic recall.", @search]
  defp details("timeout", _), do: ["Recall reached its deadline.", @search]
  defp details("retry_withheld", _), do: ["The retry could not reuse verified evidence.", @search]

  defp details("withheld", _),
    do: ["The final request did not confirm the proposed quote.", @search]

  defp details("ambiguous", _),
    do: [
      "Use /agent-memory search session QUERY or /agent-memory search project QUERY to compare matches."
    ]

  defp details(_, "proposed"),
    do: ["Local suggestion only. Inspect with /agent-memory suggestion.", @search]

  defp details(_, "timeout"), do: ["The local lookup timed out.", @search]
  defp details(_, "skipped"), do: ["Local lookup skipped.", @search]
  defp details(_, "conflict"), do: ["Several local matches competed.", @search]

  defp details(_, reason) when reason in ~w(indexing incompatible unavailable disabled),
    do: ["Check /agent-memory status project.", @search]

  defp details(_, _), do: [@search]
end
