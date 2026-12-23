defmodule Lemieux.Extensions.AgentMemory.Receipt do
  @moduledoc false
  alias Lemieux.Entry
  alias Lemieux.Extensions.SourceMemory

  @namespaces ~w(agent_memory.recall continuity.recall)
  @success ~w(selected reused already_visible)

  @doc "Renders the memory notice for a matching transcript entry."
  @spec notice(entry :: Entry.t()) :: String.t() | nil
  def notice(%{
        type: :extension_state,
        payload: %{"namespace" => ns, "value" => %{"outcome" => outcome}}
      })
      when ns in @namespaces and
             outcome in ~w(not_found unauthorized unavailable over_budget timeout conflict source_transformed stale retry_withheld capture_pending invalid_query),
      do: "Memory recall unavailable (#{outcome})."

  def notice(%{
        type: :extension_state,
        payload: %{
          "namespace" => "continuity.capture",
          "value" => %{"status" => "saved", "id" => id}
        }
      }),
      do: "Saved project memory @#{id}. Inspect with /agent-memory show project @#{id}."

  def notice(%{type: :extension_state, payload: %{"namespace" => "continuity.capture"}}),
    do: "Could not save project memory. Check /agent-memory status project."

  def notice(_entry), do: nil

  @doc "Finds the last agent memory receipt in the transcript."
  @spec latest(entries :: [Entry.t()]) :: map() | nil
  def latest(entries) do
    case Enum.find(
           Enum.reverse(entries),
           &(&1.type == :extension_state and &1.payload["namespace"] in @namespaces)
         ) do
      nil -> nil
      entry -> verify(entry.payload["value"], entries)
    end
  end

  @doc "Summarizes memory use in the selected mode."
  @spec summary(mode :: atom(), entries :: [Entry.t()]) :: map()
  def summary(mode, entries) do
    snapshots = for %{type: :request, payload: p} <- entries, into: %{}, do: {p["id"], p}

    receipts =
      for %{type: :extension_state, payload: %{"namespace" => ns, "value" => value}} <-
            entries,
          ns in @namespaces,
          do: verified(value, snapshots[value["request_id"]])

    summarize(mode, receipts, calls(entries))
  end

  defp calls(entries) do
    for %{
          type: :tool_result,
          payload: %{"name" => "agent_memory", "structured_content" => data} = p
        } <- entries,
        is_map(data),
        p["error"] != true,
        do: data
  end

  defp summarize(mode, receipts, calls) do
    latest = List.last(receipts, %{})
    recalled = for %{"historical_evidence" => %{"key" => key}} <- calls, do: key
    searched = for %{"matches" => rows} <- calls, is_list(rows), %{"key" => key} <- rows, do: key
    delivered = for %{"delivered" => true, "keys" => keys} <- receipts, key <- keys, do: key

    %{
      "mode" => Atom.to_string(mode),
      "outcome" => latest["outcome"] || "not_requested",
      "added_bytes" =>
        Enum.sum(for %{"delivered" => true, "added_bytes" => n} <- receipts, do: n),
      "recalled" => Enum.uniq(delivered ++ recalled ++ searched),
      "recorded" => Enum.uniq(for %{"recorded" => %{"key" => key}} <- calls, do: key),
      "forgotten" => Enum.uniq(for %{"forgotten" => key} <- calls, do: key),
      "receipts" =>
        Enum.map(
          receipts,
          &Map.take(&1, ~w(request_id outcome required keys delivered added_bytes reason))
        )
    }
  end

  @doc "Checks recorded memory delivery against the transcript."
  @spec verify(receipt :: map(), entries :: [Entry.t()]) :: map()
  def verify(receipt, entries) do
    snapshot =
      Enum.find(entries, &(&1.type == :request and &1.payload["id"] == receipt["request_id"]))

    verified(receipt, snapshot && snapshot.payload)
  end

  defp verified(receipt, snapshot) do
    delivered = not is_nil(snapshot) and SourceMemory.delivered?(receipt, snapshot)

    outcome =
      if not delivered and receipt["outcome"] in @success,
        do: "withheld",
        else: receipt["outcome"]

    Map.merge(receipt, %{"delivered" => delivered, "outcome" => outcome})
  end
end
