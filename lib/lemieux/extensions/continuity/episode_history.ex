defmodule Lemieux.Extensions.Continuity.EpisodeHistory do
  @moduledoc false

  alias Lemieux.Contract
  alias Lemieux.Extensions.Continuity.EpisodeReader
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Event

  @max_sources 128

  # Only pins enter the verification task. In particular, a search result,
  # a tool's output and a generated answer never become original evidence.
  @doc "Derives episode claims for the current selection."
  @spec claims(config :: map() | nil, current :: [map()]) :: list()
  def claims(nil, _), do: []

  def claims(_, current) do
    current
    |> Stream.flat_map(&sources/1)
    |> Stream.filter(&pinned?/1)
    |> Stream.map(&Map.take(&1, ~w(key revision)))
    |> Stream.uniq()
    |> Enum.take(@max_sources)
  end

  defp sources(%{
         type: :extension_state,
         payload: %{"namespace" => "continuity.recall", "value" => %{"sources" => refs}}
       })
       when is_list(refs), do: refs

  defp sources(%{type: :tool_result, payload: %{"structured_content" => %{"matches" => refs}}})
       when is_list(refs), do: refs

  defp sources(%{type: :compaction, payload: %{"provenance" => %{"sources" => refs}}})
       when is_list(refs), do: refs

  defp sources(_), do: []

  defp pinned?(%{"kind" => "episode", "key" => key, "revision" => rev}),
    do: Event.digest?(key) and Event.digest?(rev)

  defp pinned?(_), do: false

  @doc "Revalidates episode claims against the current read grant."
  @spec verify(config :: map() | nil, id :: String.t(), claims :: list(), grant :: String.t()) ::
          {:ok, String.t(), integer(), map()} | {:error, term()}
  def verify(nil, _, _, grant), do: {:ok, grant, -1, %{}}

  def verify(%{reader: reader}, id, claims, grant) do
    with {:ok, history} <- EpisodeReader.reader(reader, id),
         {:ok, floor, local} <- Episodes.references(history, id),
         refs = Enum.reduce(Episodes.verified(history, claims), local, &index_pin/2),
         :ok <- EpisodeReader.current(reader, id, history) do
      digest = Contract.sha256([grant, Episodes.binding_digest(history)])
      {:ok, digest, floor, refs}
    end
  end

  # A revoked pin invalidates only its dependent answers. The lookup key
  # includes the episode revision and ordinal. Never join another origin's
  # event ID directly to a local message that happens to have that ID.
  defp index_pin(pin, refs), do: Map.put(refs, {:episode, pin["key"]}, [pin])

  # Hosts mark enrolled sources before publishing them. A later session
  # with no grant still has to recognize protected originals in its tail.
  @doc "Retains the origin information needed to check referenced entries."
  @spec protect_origins(refs :: map(), entries :: [struct()]) :: map()
  def protect_origins(refs, entries) do
    for %{
          type: :extension_state,
          payload: %{"namespace" => "continuity.sources", "value" => %{"ids" => ids}}
        } <- entries,
        is_list(ids),
        id <- ids,
        reduce: refs do
      acc -> Map.put_new(acc, id, :withheld)
    end
  end

  @doc "Drops obsolete references while preserving dependencies of recent entries."
  @spec prune(refs :: map(), recent :: [map()], floor :: integer()) :: map()
  def prune(refs, _, -1), do: refs

  def prune(refs, recent, floor) do
    # A pruned batch no longer carries its source IDs. Withhold the entire
    # retired prefix using physical positions, including legacy transcripts.
    recent
    |> Enum.reverse()
    |> Enum.take(floor + 1)
    |> Enum.reduce(refs, &Map.put(&2, &1.id, :withheld))
  end
end
