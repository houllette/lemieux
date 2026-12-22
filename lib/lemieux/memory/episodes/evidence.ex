defmodule Lemieux.Memory.Episodes.Evidence do
  @moduledoc false
  alias Lemieux.Contract
  alias Lemieux.Memory.Episodes.Event

  @fields ~w(kind collection key revision episode_id episode_revision offset count session_id entry_id source_revision
             attribution event range locator tool source_workspace occurred_at expires_at outcome)
  @digests ~w(collection key revision episode_revision source_revision)
  @ids ~w(session_id entry_id episode_id)
  @optional ~w(locator tool source_workspace outcome)

  @doc "Identifies a source position within a particular episode revision."
  @spec key(revision :: String.t(), offset :: integer()) :: String.t()
  def key(revision, offset), do: Contract.sha256([revision, ":", Integer.to_string(offset)])

  @doc "Builds a bound evidence row from an episode and one of its sources."
  @spec row(episode :: map(), source :: map(), offset :: integer(), binding :: String.t()) ::
          map()
  def row(episode, source, offset, binding) do
    citation =
      source
      |> Map.drop(["time", "position"])
      |> Map.merge(%{
        "kind" => "episode",
        "collection" => binding,
        "key" => key(episode["revision"], offset),
        "offset" => offset,
        "count" => length(episode["sources"]),
        "episode_id" => episode["id"],
        "episode_revision" => episode["revision"],
        "expires_at" => episode["expires_at"],
        "outcome" => episode["outcome"]
      })
      |> Map.reject(fn {_, value} -> is_nil(value) end)

    Map.put(citation, "revision", Contract.digest(citation))
  end

  @doc "Extracts the reference needed to find this evidence again."
  @spec ref(row :: map()) :: map()
  def ref(row), do: Map.take(row, @fields)

  @doc "Validates the fields required for an episode reference."
  @spec valid_ref?(row :: term()) :: boolean()
  def valid_ref?(%{"kind" => "episode", "range" => [start, size]} = row) do
    Map.keys(row) -- @fields == [] and
      start in 0..9_223_372_036_854_775_807 and size in 1..4096 and
      identifiers?(row) and
      timestamp?(row["occurred_at"]) and current?(row["expires_at"]) and attributed?(row)
  end

  def valid_ref?(_), do: false

  defp identifiers?(row) do
    Enum.all?(@digests, &Event.digest?(row[&1])) and
      Enum.all?(@ids, &Event.id?(row[&1])) and
      Enum.all?(@optional, &Event.optional_id?(row[&1])) and
      row["count"] in 1..8 and row["offset"] in 0..7 and row["offset"] < row["count"] and
      row["key"] == key(row["episode_revision"], row["offset"])
  end

  @doc "Checks the complete evidence row before use."
  @spec valid?(row :: term()) :: boolean()
  def valid?(%{"excerpt" => text, "range" => [_, size]} = row)
      when is_binary(text) and byte_size(text) == size do
    valid_ref?(Map.delete(row, "excerpt")) and String.valid?(text) and
      Contract.verify_digest(row, "revision") == :ok
  end

  def valid?(_), do: false

  defp current?(nil), do: true
  defp current?(expiry), do: Event.seconds?(expiry) and expiry > System.system_time(:second)

  defp attributed?(%{"event" => "decision", "attribution" => "user"} = row),
    do: is_nil(row["tool"])

  defp attributed?(%{"event" => "dialogue", "attribution" => who} = row),
    do: who in ["user", "assistant"] and is_nil(row["tool"])

  defp attributed?(%{"event" => event, "attribution" => "tool"} = row)
       when event in ["observation", "outcome"],
       do: Event.id?(row["tool"]) and Event.id?(row["source_workspace"])

  defp attributed?(_), do: false

  defp timestamp?(text) when is_binary(text) and byte_size(text) <= 40,
    do: match?({:ok, _, _}, DateTime.from_iso8601(text))

  defp timestamp?(_), do: false
end
