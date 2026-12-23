defmodule Lemieux.Memory.Episodes.Catalog do
  @moduledoc false

  alias Lemieux.Memory.Episodes.{Evidence, Query}

  defstruct records: %{},
            heads: %{},
            retired: MapSet.new(),
            owners: %{},
            keys: %{},
            floors: %{},
            postings: %{},
            days: MapSet.new(),
            summaries: %{}

  @type t :: %__MODULE__{}

  @doc "Restores the episode catalog from its stored records and retention state."
  @spec restore(
          records :: map(),
          hints :: map(),
          floors :: map(),
          retired :: MapSet.t(),
          limit :: pos_integer(),
          searchable? :: boolean()
        ) ::
          {:ok, t()} | {:error, :capacity}
  def restore(records, hints, floors, retired, limit, searchable? \\ true)

  def restore(records, hints, floors, retired, limit, searchable?)
      when map_size(records) <= limit do
    catalog = %__MODULE__{records: records, summaries: hints, floors: floors, retired: retired}
    bounded(rebuild(catalog, searchable?), limit)
  end

  def restore(_, _, _, _, _, _), do: {:error, :capacity}

  @doc "Applies an episode event under the catalog size limit."
  @spec change(catalog :: t(), event :: tuple(), limit :: pos_integer()) ::
          {:ok, t()} | {:error, atom()}
  def change(%{postings: nil}, _, _), do: {:error, :read_only}

  def change(catalog, {:put, episode}, limit) do
    revision = episode["revision"]
    sources = episode["sources"]

    cond do
      Map.has_key?(catalog.records, revision) -> {:ok, catalog}
      Enum.all?(sources, &pruned?(catalog, &1)) -> {:error, :pruned}
      Enum.any?(sources, &pruned?(catalog, &1)) -> {:error, :partially_pruned}
      Enum.any?(sources, &claimed?(catalog, &1)) -> {:error, :source_changed}
      map_size(catalog.records) >= limit -> {:error, :capacity}
      true -> bounded(install(catalog, episode), limit)
    end
  end

  def change(catalog, {:forget, revision}, _limit) do
    case catalog.records[revision] do
      nil ->
        {:error, :not_found}

      %{"forgotten" => true} ->
        {:ok, catalog}

      episode ->
        records = Map.put(catalog.records, revision, marker(episode))

        {:ok,
         rebuild(%{
           catalog
           | records: records,
             summaries: Map.delete(catalog.summaries, revision)
         })}
    end
  end

  def change(catalog, {:summary, hint}, _limit) do
    revision = hint["episode_revision"]
    previous = catalog.summaries[revision]

    cond do
      not live?(catalog, revision) ->
        {:error, :stale}

      previous == hint ->
        {:ok, catalog}

      hint["previous"] != previous["revision"] ->
        {:error, :stale}

      true ->
        {:ok, update_summary(catalog, revision, hint)}
    end
  end

  def change(catalog, {:clear_summary, revision, previous}, _) do
    if live?(catalog, revision) and catalog.summaries[revision]["revision"] == previous do
      {:ok, update_summary(catalog, revision, nil)}
    else
      {:error, :stale}
    end
  end

  def change(catalog, {:prune, through}, limit) do
    floors = Map.merge(catalog.floors, through, fn _, a, b -> max(a, b) end)
    updated = %{catalog | floors: floors}

    {removed, keep} = Enum.split_with(catalog.records, &removable?(updated, &1))

    records =
      Map.new(keep, fn {revision, episode} ->
        if Enum.any?(episode["sources"], &pruned?(updated, &1)),
          do: {revision, marker(episode)},
          else: {revision, episode}
      end)

    # A correction can precede an older source from another writer. Keep
    # the edge until that predecessor itself is below a durable cutoff.
    retired =
      MapSet.difference(catalog.retired, MapSet.new(removed, fn {rev, e} -> {e["id"], rev} end))

    hints = Map.filter(catalog.summaries, fn {rev, _} -> live?(updated, rev) end)
    bounded(rebuild(%{updated | records: records, retired: retired, summaries: hints}), limit)
  end

  # A summary changes no sources, heads or ownership. Reindex just its
  # spans, using the same rule on live updates and on journal recovery.
  defp update_summary(catalog, revision, hint) do
    sources = catalog.records[revision]["sources"]
    previous = hint_text(catalog.summaries[revision], sources)
    next = hint_text(hint, sources)

    hints =
      if hint,
        do: Map.put(catalog.summaries, revision, hint),
        else: Map.delete(catalog.summaries, revision)

    postings =
      sources
      |> Enum.with_index()
      |> Enum.reduce(catalog.postings, fn {_, offset}, index ->
        Query.replace_hint(index, Evidence.key(revision, offset), previous, next)
      end)

    %{catalog | summaries: hints, postings: postings}
  end

  defp hint_text(nil, _sources), do: nil

  defp hint_text(%{"text" => text}, sources) do
    # A hint belongs to the whole episode. A prefix ending midway through
    # "Yorkshire" must not add "York" to any of its other passages either.
    unless Enum.any?(sources, &String.starts_with?(&1["excerpt"], text)), do: text
  end

  defp bounded(catalog, limit) do
    if map_size(catalog.floors) <= 4096 and MapSet.size(catalog.retired) <= limit * 8,
      do: {:ok, catalog},
      else: {:error, :capacity}
  end

  defp marker(episode) do
    episode
    |> Map.take(~w(id revision supersedes))
    |> Map.put("forgotten", true)
    |> Map.put(
      "sources",
      Enum.map(episode["sources"], &Map.take(&1, ~w(session_id entry_id position)))
    )
  end

  # Dropping just one side of a conflict would turn the remaining head
  # into a winner without a resolution. Keep its tombstone until either
  # every side is below the cutoff or the host resolves the conflict.
  defp removable?(catalog, {revision, episode}) do
    heads = catalog.heads[episode["id"]]

    covered?(catalog, episode) and
      (not MapSet.member?(heads, revision) or
         Enum.all?(heads, &covered?(catalog, catalog.records[&1])))
  end

  defp covered?(catalog, episode), do: Enum.all?(episode["sources"], &pruned?(catalog, &1))

  defp pruned?(catalog, source),
    do: source["position"] <= Map.get(catalog.floors, source["session_id"], -1)

  defp claimed?(catalog, source),
    do: not is_nil(get_in(catalog.owners, [source["session_id"], source["entry_id"]]))

  # A source belongs to one revision in a given collection. This prevents
  # a second grouping of the very same turn from bypassing withdrawal.
  defp install(catalog, episode) do
    revision = episode["revision"]
    id = episode["id"]
    parents = MapSet.new(episode["supersedes"])
    retired = MapSet.union(catalog.retired, MapSet.new(parents, &{id, &1}))

    heads =
      Map.get(catalog.heads, id, MapSet.new())
      |> MapSet.put(revision)
      |> MapSet.difference(parents)

    heads =
      if MapSet.member?(retired, {id, revision}), do: MapSet.delete(heads, revision), else: heads

    updated = %{
      catalog
      | records: Map.put(catalog.records, revision, episode),
        heads: Map.put(catalog.heads, id, heads),
        retired: retired
    }

    hint = hint_text(catalog.summaries[revision], episode["sources"])

    episode["sources"]
    |> Enum.with_index()
    |> Enum.reduce(updated, fn {source, offset}, acc ->
      origin = source["session_id"]
      entries = Map.put(Map.get(acc.owners, origin, %{}), source["entry_id"], revision)
      acc = %{acc | owners: Map.put(acc.owners, origin, entries)}
      if episode["forgotten"], do: acc, else: index(acc, episode, source, offset, hint)
    end)
  end

  # A short-lived verification snapshot still validates every batch,
  # resolves supersession and checks the current grant. Only a search
  # needs to tokenize the entire history. Never reuse a pin-only view
  # for writes or as an empty word index.
  defp index(catalog, episode, source, offset, hint) do
    revision = episode["revision"]
    key = Evidence.key(revision, offset)
    catalog = %{catalog | keys: Map.put(catalog.keys, key, {revision, offset})}
    if catalog.postings, do: searchable(catalog, key, episode, source, hint), else: catalog
  end

  defp searchable(catalog, key, episode, source, hint) do
    postings = Query.index(catalog.postings, key, episode, source)
    postings = Query.replace_hint(postings, key, nil, hint)

    %{
      catalog
      | postings: postings,
        days: MapSet.put(catalog.days, Integer.floor_div(source["time"], 86_400))
    }
  end

  defp rebuild(catalog, searchable? \\ true) do
    base = %__MODULE__{
      postings: if(searchable?, do: %{}),
      retired: catalog.retired,
      floors: catalog.floors,
      summaries: catalog.summaries
    }

    Enum.reduce(Map.values(catalog.records), base, &install(&2, &1))
  end

  defp live?(catalog, revision) do
    episode = catalog.records[revision]

    episode != nil and catalog.heads[episode["id"]] == MapSet.new([revision]) and
      episode["forgotten"] != true and
      (is_nil(episode["expires_at"]) or episode["expires_at"] > System.system_time(:second)) and
      not Enum.any?(episode["sources"], &pruned?(catalog, &1))
  end

  # A cutoff is inclusive. A later withdrawal must never move a cutoff
  # past an earlier live entry or resolve a conflict by deleting one side.
  @doc "Returns the retired prefixes retained to prevent stale history from returning."
  @spec retired_prefixes(catalog :: t()) :: map()
  def retired_prefixes(catalog) do
    sources =
      for {revision, episode} <- catalog.records,
          heads = catalog.heads[episode["id"]],
          keep <- [live?(catalog, revision) or (MapSet.size(heads) > 1 and revision in heads)],
          source <- episode["sources"],
          do: {source["session_id"], source["position"], keep}

    sources
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.flat_map(fn {id, positions} ->
      first = Enum.min(for({_, n, true} <- positions, do: n), fn -> :infinity end)
      prefix = for {_, n, false} <- positions, n < first, do: n
      if prefix == [], do: [], else: [{id, Enum.max(prefix)}]
    end)
    |> Map.new()
  end

  @doc "Finds catalog rows matching the query and reader binding."
  @spec candidates(catalog :: t(), binding :: String.t(), query :: map()) :: [map()]
  def candidates(catalog, binding, query) do
    for key <- Query.candidates(catalog, query),
        {revision, offset} = catalog.keys[key],
        live?(catalog, revision),
        episode = catalog.records[revision],
        source = Enum.at(episode["sources"], offset),
        source["session_id"] != query.exclude_origin,
        source["time"] in query.from..query.to do
      pin = Evidence.ref(Evidence.row(episode, source, offset, binding))
      hints = terms(catalog, key, :hint, query.words)

      %{
        pin: pin,
        offset: offset,
        time: episode["to"],
        words: terms(catalog, key, :word, query.words),
        hint: hint(hints, episode, binding)
      }
    end
  end

  defp terms(catalog, key, type, words) do
    for word <- words, keys = catalog.postings[{type, word}], MapSet.member?(keys, key), do: word
  end

  defp hint([], _, _), do: nil

  defp hint(words, episode, binding),
    do: %{
      sources: Enum.map(rows(episode, binding), &Evidence.ref/1),
      words: words
    }

  @doc "Resolves pinned sources with the requested amount of neighboring context."
  @spec fetch(catalog :: t(), binding :: String.t(), pins :: list(), radius :: integer()) ::
          {:ok, [map()]} | {:error, :stale}
  def fetch(catalog, binding, pins, radius) do
    Enum.reduce_while(pins, {:ok, []}, fn {key, expected}, {:ok, acc} ->
      with {revision, offset} <- catalog.keys[key],
           true <- live?(catalog, revision),
           rows = rows(catalog.records[revision], binding),
           %{"revision" => ^expected} <- Enum.at(rows, offset) do
        neighbors = Enum.slice(rows, max(0, offset - radius)..(offset + radius))
        {:cont, {:ok, acc ++ neighbors}}
      else
        _ -> {:halt, {:error, :stale}}
      end
    end)
  end

  defp rows(episode, binding) do
    Enum.with_index(episode["sources"], fn source, offset ->
      Evidence.row(episode, source, offset, binding)
    end)
  end

  @doc "Finds references to an origin within the specified binding."
  @spec references(catalog :: t(), binding :: String.t(), origin :: String.t()) ::
          {:ok, integer(), map()}
  def references(catalog, binding, origin) do
    refs =
      Map.new(Map.get(catalog.owners, origin, %{}), fn {id, revision} ->
        {id, entry_refs(catalog, revision, binding, origin, id)}
      end)

    {:ok, Map.get(catalog.floors, origin, -1), refs}
  end

  defp entry_refs(catalog, revision, binding, origin, id) do
    if live?(catalog, revision) do
      for row <- rows(catalog.records[revision], binding),
          row["session_id"] == origin and row["entry_id"] == id,
          do: Evidence.ref(row)
    else
      :withheld
    end
  end
end
