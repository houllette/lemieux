defmodule Lemieux.Memory.Episodes.Query do
  @moduledoc false
  alias Lemieux.Memory
  alias Lemieux.Memory.Episodes.Event
  alias Lemieux.Memory.{Focus, Terms}

  @filters [:text, :id, :task, :from, :to, :tags, :related, :kind]
  @defaults %{
    text: nil,
    id: nil,
    task: nil,
    from: -62_167_219_200,
    to: 253_402_300_799,
    tags: [],
    related: [],
    kind: nil
  }

  @doc "Normalizes the episode filters and requested result limit."
  @spec new(filters :: map(), options :: keyword(), limit :: pos_integer()) ::
          {:ok, map()} | {:error, :invalid_query}
  def new(%{relation: relation, subject: name} = route, options, limit) do
    with true <- Map.keys(route) -- [:relation, :subject, :hops] == [],
         true <- relation in [:current, :lineage, :impact, :dependencies],
         true <- Event.id?(name) and String.trim(name) != "" and Map.get(route, :hops, 1) in 1..3,
         true <- Keyword.keyword?(options),
         {:ok, opts} <- Keyword.validate(options, limit: limit, mode: :explicit),
         true <- opts[:limit] in 1..limit and opts[:mode] in [:automatic, :explicit] do
      {:ok, %{relationship: route, limit: opts[:limit]}}
    else
      _ -> {:error, :invalid_query}
    end
  end

  def new(filters, options, limit) when is_map(filters) and map_size(filters) > 0 do
    params = Map.merge(@defaults, filters)

    with true <- Keyword.keyword?(options),
         true <- Map.keys(filters) -- @filters == [] and valid?(params),
         true <- Enum.all?(Map.values(filters), &(&1 not in [nil, []])),
         {:ok, opts} <-
           Keyword.validate(options, limit: limit, mode: :explicit, exclude_origin: nil),
         true <- opts[:limit] in 1..limit and opts[:mode] in [:automatic, :explicit],
         true <- Event.optional_id?(opts[:exclude_origin]),
         true <- anchored?(params, opts[:mode]) do
      words = if params.text, do: Terms.query(params.text), else: []
      {:ok, params |> Map.merge(Map.new(opts)) |> Map.put(:words, words)}
    else
      _ -> {:error, :invalid_query}
    end
  end

  def new(_, _, _), do: {:error, :invalid_query}

  defp valid?(q) do
    (is_nil(q.text) or Memory.Search.valid_query?(q.text)) and
      Event.optional_id?(q.id) and Event.optional_id?(q.task) and
      Event.ids?(q.tags) and Event.ids?(q.related) and
      q.kind in [nil, :decision, :dialogue, :observation, :outcome] and
      time_range?(q.from, q.to)
  end

  defp time_range?(from, to), do: Event.seconds?(from) and Event.seconds?(to) and from <= to

  defp anchored?(q, :automatic), do: not is_nil(q.text || q.id || q.task)
  defp anchored?(_, :explicit), do: true

  @doc "Adds one episode source to the query index."
  @spec index(postings :: map(), key :: String.t(), episode :: map(), source :: map()) :: map()
  def index(postings, key, episode, source) do
    fields = [
      {:id, episode["id"]},
      {:task, episode["task"]},
      {:kind, source["event"]},
      {:day, Integer.floor_div(source["time"], 86_400)}
    ]

    fields = fields ++ tagged(:tag, episode["tags"]) ++ tagged(:related, episode["related"])
    index_words(add(postings, key, fields), key, source["excerpt"], :word)
  end

  @doc "Replaces one source’s summary terms without changing its original search terms."
  @spec replace_hint(
          postings :: map(),
          key :: String.t(),
          previous :: String.t() | nil,
          next :: String.t() | nil
        ) :: map()
  def replace_hint(postings, _key, text, text), do: postings

  def replace_hint(postings, key, previous, next) do
    updated = if previous, do: drop_hint(postings, key, previous), else: postings
    if next, do: index_words(updated, key, next, :hint), else: updated
  end

  defp drop_hint(postings, key, text) do
    Enum.reduce(Terms.document(text), postings, fn word, acc ->
      field = {:hint, word}
      remaining = MapSet.delete(Map.fetch!(acc, field), key)

      if MapSet.size(remaining) == 0,
        do: Map.delete(acc, field),
        else: Map.put(acc, field, remaining)
    end)
  end

  @doc "Adds typed search terms for the supplied text."
  @spec index_words(postings :: map(), key :: String.t(), text :: String.t(), type :: atom()) ::
          map()
  def index_words(postings, key, text, type),
    do: add(postings, key, tagged(type, Terms.document(text)))

  defp tagged(type, items), do: Enum.map(items, &{type, &1})

  defp add(postings, key, fields) do
    Enum.reduce(Enum.uniq(fields), postings, fn field, acc ->
      Map.update(acc, field, MapSet.new([key]), &MapSet.put(&1, key))
    end)
  end

  @doc "Finds source identifiers that may match the query."
  @spec candidates(index :: map(), query :: map()) :: MapSet.t()
  def candidates(index, q) do
    filters = [id: q.id, task: q.task, kind: q.kind && Atom.to_string(q.kind)]

    required =
      Enum.reject(filters, &is_nil(elem(&1, 1))) ++
        tagged(:tag, q.tags) ++ tagged(:related, q.related)

    sets = Enum.map(required, &Map.get(index.postings, &1, MapSet.new()))
    sets = if q.text, do: [word_keys(index.postings, q.words) | sets], else: sets

    case sets do
      [] -> dates(index.days, index.postings, q)
      _ -> sets |> Enum.sort_by(&MapSet.size/1) |> Enum.reduce(&MapSet.intersection/2)
    end
  end

  defp word_keys(postings, words) do
    Enum.reduce(tagged(:word, words) ++ tagged(:hint, words), MapSet.new(), fn term, keys ->
      MapSet.union(keys, Map.get(postings, term, MapSet.new()))
    end)
  end

  defp dates(days, postings, q) do
    first = Integer.floor_div(q.from, 86_400)
    last = Integer.floor_div(q.to, 86_400)

    Enum.reduce(days, MapSet.new(), fn day, keys ->
      if day in first..last, do: MapSet.union(keys, postings[{:day, day}]), else: keys
    end)
  end

  # Permissions run in the reader, never inside the serialized writer.
  # A derived hint can influence ranking only under all of its source grants.
  @doc "Selects permitted rows from the matching candidates."
  @spec select(candidates :: [map()], query :: map(), permit :: (map() -> boolean())) :: [map()]
  def select(candidates, q, permit) do
    case resolve(candidates, q, permit) do
      {:ok, pins} -> pins
      {:error, :conflict} -> []
    end
  end

  # The local project host combines two record formats. A tie in one
  # cannot count as a miss and silently elect a record in the other.
  @doc "Resolves the query with the supplied per-row access check."
  @spec resolve(candidates :: [map()], query :: map(), permit :: (map() -> boolean())) ::
          {:ok, [map()]} | {:error, :conflict}
  def resolve(candidates, q, permit) do
    candidates
    |> Enum.filter(&permit.(&1.pin))
    |> Enum.map(&score(&1, q, permit))
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(fn {score, row} -> {-score, -row.time, row.pin["episode_id"], row.offset} end)
    |> choose(q)
    |> limit(q)
  end

  defp limit(:conflict, _), do: {:error, :conflict}

  defp limit(rows, %{mode: :automatic, limit: limit}) when length(rows) > limit,
    do: {:error, :conflict}

  defp limit(rows, q), do: {:ok, Enum.map(Enum.take(rows, q.limit), fn {_, row} -> row.pin end)}

  defp score(row, %{text: nil}, _), do: {1.0, row}

  defp score(row, q, permit) do
    words =
      if row.hint && Enum.all?(row.hint.sources, permit),
        do: Enum.uniq(row.words ++ row.hint.words),
        else: row.words

    hits = length(words)

    if hits > 0 and (q.mode == :explicit or Terms.compatible?(q.words, words)),
      do: {hits / length(q.words), row}
  end

  defp choose([], _), do: []
  defp choose(rows, %{mode: :explicit}), do: rows

  defp choose([{best, first} | _] = rows, q) do
    other =
      Enum.find(rows, fn {_, row} ->
        row.pin["episode_revision"] != first.pin["episode_revision"]
      end)

    weak = q.text != nil and (not Focus.eligible?(q.text) or length(q.words) < 2 or best < 2 / 3)
    tied = other != nil and best - elem(other, 0) < 0.1

    cond do
      weak ->
        []

      tied ->
        :conflict

      true ->
        rows
        |> Enum.filter(fn {score, row} ->
          row.pin["episode_revision"] == first.pin["episode_revision"] and score >= 2 / 3
        end)
        |> Enum.sort_by(fn {_, row} -> row.offset end)
    end
  end
end
