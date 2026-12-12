defmodule RelationsMemory.Migration do
  @moduledoc """
  Seed an empty keyed graph from an approved active transcript record.
  Pause writers and retire the old delivery queue before cutover. Historical
  tombstones, operator-only entries and the cleanup cutoff need their own
  source log. Recheck consent before supplying each row.
  """
  alias Lemieux.{Contract, Entry, Memory, Store}

  @spec copy(store :: Store.t(), target :: Memory.t(), row :: map()) ::
          {:ok, map()} | {:error, term()}
  def copy(store, target, %{"origin" => "transcript", "session_id" => id} = row) do
    with true <- Memory.scope(target) == row["scope"],
         {:ok, entries} <- Store.read(store, id),
         %Entry{} = source <- Enum.find(entries, &(&1.id == row["entry_id"])),
         true <- Contract.sha256(Entry.encode!(source)) == row["revision"],
         true <- expiry(source, target.ttl_seconds) == row["expires_at"] do
      Memory.record(target, {id, source}, %{key: row["key"], excerpt: row["excerpt"]})
    else
      {:error, _} = error -> error
      _ -> {:error, :source_mismatch}
    end
  end

  def copy(_, _, _), do: {:error, :source_mismatch}

  defp expiry(_, nil), do: nil
  defp expiry(entry, seconds), do: DateTime.to_unix(entry.at) + seconds
end
