defmodule Lemieux.CLI.ProjectMemory.Store do
  @moduledoc false
  @behaviour Lemieux.Memory.Episodes.Backend

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.Extensions.AgentMemory.Storage.Project
  alias Lemieux.Memory.Episodes.{Catalog, Evidence, Journal, Query}

  # A second terminal must be able to withdraw evidence while lmx is open.
  # Take the normal journal lock for one snapshot or commit. Run user policy
  # outside the lock and check the manifest again before accepting the result.
  # Keep the stock host small. Larger deployments can own a long-lived Local.
  @limit 512

  @doc "Runs a project store operation with the appropriate lock and access mode."
  @spec locked(
          directory :: Path.t(),
          operation :: function(),
          mode :: :create | :existing | :pins
        ) ::
          term()
  def locked(directory, operation, mode \\ :existing) do
    path = Path.join(directory, "history")

    with :ok <- Project.directory(directory, false),
         :ok <- Project.directory(path, mode == :create),
         {:ok, journal, catalog} <- open(path, Path.basename(directory), mode, 20) do
      try do
        operation.(journal, catalog)
      after
        Journal.close(journal)
      end
    end
  end

  defp open(_, _, _, 0), do: {:error, :busy}

  defp open(path, scope, mode, attempts) do
    case Journal.open(path, scope, @limit, mode) do
      {:error, {:locked, _}} ->
        Process.sleep(5)
        open(path, scope, mode, attempts - 1)

      result ->
        result
    end
  end

  @impl true
  def apply_event(%{scope: scope} = policy, scope, event) do
    update(policy, fn catalog ->
      with :ok <- check_head(catalog, event), do: Catalog.change(catalog, event, @limit)
    end)
  end

  def apply_event(_, _, _), do: {:error, :unauthorized}

  # Consent must remain revocable even when the journal cannot open.
  # Serialize writers and changes to the independent consent file in
  # the parent directory. Never invoke an external policy under this lock.
  defp update(policy, change) do
    with :ok <- Project.directory(policy.directory, false) do
      Project.locked(policy.directory, fn ->
        locked(policy.directory, &apply_change(policy, change, &1, &2))
      end)
    end
  end

  defp apply_change(policy, change, journal, catalog) do
    with true <- ProjectMemory.current?(policy) or {:error, :unauthorized},
         {:ok, changed} <- change.(catalog) do
      commit(journal, catalog, changed)
    end
  end

  @doc "Reads the operator hint associated with a specific source revision."
  @spec hint(policy :: map(), source :: map()) :: {:ok, map() | nil} | {:error, term()}
  def hint(%{operator: true} = policy, source) do
    read(policy, policy.scope, :pins, fn catalog ->
      pairs = [{source["key"], source["revision"]}]

      with {:ok, [_]} <- Catalog.fetch(catalog, source["collection"], pairs, 0),
           do: {:ok, catalog.summaries[source["episode_revision"]]}
    end)
  end

  @doc "Clears a hint using the expected revisions to guard against stale changes."
  @spec clear_hint(policy :: map(), revision :: binary(), previous :: binary() | nil) ::
          :ok | {:error, term()}
  def clear_hint(%{operator: true} = policy, revision, previous) do
    update(policy, &Catalog.change(&1, {:clear_summary, revision, previous}, @limit))
  end

  @doc "Applies the project's history retention rules."
  @spec prune(policy :: map()) :: :ok | {:error, term()}
  def prune(%{operator: true} = policy) do
    update(policy, fn catalog ->
      Catalog.change(catalog, {:prune, Catalog.retired_prefixes(catalog)}, @limit)
    end)
  end

  # Concurrent replacements must never create competing heads. A writer
  # that inspected an older head must review the winning correction first.
  defp check_head(catalog, {:put, record}) do
    heads = Map.get(catalog.heads, record["id"], MapSet.new())

    cond do
      Map.has_key?(catalog.records, record["revision"]) -> :ok
      heads != MapSet.new(record["supersedes"]) -> {:error, :conflict}
      Enum.any?(heads, &(catalog.records[&1]["forgotten"] == true)) -> {:error, :conflict}
      true -> :ok
    end
  end

  defp check_head(catalog, {:forget, revision}) do
    case catalog.records[revision] do
      nil -> {:error, :not_found}
      record -> if revision in catalog.heads[record["id"]], do: :ok, else: {:error, :conflict}
    end
  end

  defp check_head(_, _), do: :ok

  defp commit(_, catalog, catalog), do: :ok

  defp commit(journal, before, changed) do
    with {:ok, _} <- Journal.commit(journal, before, changed), do: :ok
  end

  @impl true
  def search(policy, access, query) do
    read(policy, access.scope, :existing, &search_catalog(&1, access, query))
  end

  @doc "Searches the episode catalog with the supplied authority and filters."
  @spec search_catalog(catalog :: Catalog.t(), access :: map(), query :: map()) ::
          {:ok, [map()]} | {:error, term()}
  def search_catalog(catalog, access, query) do
    rows = Catalog.candidates(with_runners(catalog, query), access.binding, query)
    Query.resolve(rows, query, access.permit)
  end

  # Remove the word prefilter but retain the matching postings. An old
  # paraphrase can beat every literal hit. All other filters still apply,
  # including the reader's origin restrictions. Only human-reviewed hints
  # can supply an alternative name in configured search.
  @doc "Collects authorized catalog rows for ranking."
  @spec ranking_rows(catalog :: Catalog.t(), access :: map(), query :: map()) :: [map()]
  def ranking_rows(catalog, access, query) do
    ranked(with_runners(catalog, query), access, %{query | text: nil})
  end

  # Passive word recall only needs the matched postings. Opening and
  # validating every document for the optional vector pass belongs inside
  # its own short deadline, even on a full journal.
  @doc "Retrieves matching rows using word search."
  @spec word_rows(policy :: map(), access :: map(), query :: map()) :: term()
  def word_rows(policy, access, query) do
    with {:ok, journal, generation, catalog} <- snapshot(policy, :existing) do
      rows = ranked(catalog, access, query)

      current = fn -> unchanged(policy, journal, generation) end
      verify = fn -> verify_rows(rows, catalog, access, query, current) end
      with :ok <- current.(), do: {:ok, rows, verify, {journal, generation, catalog}}
    end
  end

  defp unchanged(policy, journal, generation) do
    if ProjectMemory.current?(policy) and Journal.generation(journal) == {:ok, generation},
      do: :ok,
      else: {:error, :stale}
  end

  # Re-evaluate per-source permissions after the selected read. A
  # newly visible competing match is just as important as a denial.
  defp verify_rows(rows, catalog, access, query, current) do
    if rows == ranked(catalog, access, query), do: current.(), else: {:error, :stale}
  end

  defp ranked(catalog, access, query) do
    authorized(catalog, access, Catalog.candidates(catalog, access.binding, query))
  end

  @doc "Filters candidate episodes by current catalog permissions."
  @spec authorized(catalog :: Catalog.t(), access :: map(), candidates :: list()) :: [map()]
  def authorized(catalog, access, candidates) do
    for row <- candidates,
        row.pin["event"] == "decision" or row.words != [] or not is_nil(row.hint),
        access.permit.(row.pin) do
      revision = row.pin["episode_revision"]
      source = Enum.at(catalog.records[revision]["sources"], row.offset)
      hint = catalog.summaries[revision]

      if row.hint && hint["generator"] == "operator-alias-v1" &&
           Enum.all?(row.hint.sources, access.permit) do
        %{
          pin: row.pin,
          time: row.time,
          text: source["excerpt"],
          words: Enum.uniq(row.words ++ row.hint.words),
          alias: hint["text"]
        }
      else
        %{pin: row.pin, time: row.time, text: source["excerpt"], words: row.words, alias: nil}
      end
    end
  end

  @impl true
  def candidates(state, access, query), do: search(state, access, query)

  # A runner name such as "mix test" is useful for a deliberate lookup.
  # Keep these labels out of the quotation and automatic recall scores.
  defp with_runners(catalog, %{mode: :explicit, text: text}) when is_binary(text) do
    postings =
      Enum.reduce(catalog.keys, catalog.postings, fn {key, {revision, offset}}, acc ->
        case Enum.at(catalog.records[revision]["sources"], offset) do
          %{"event" => "outcome", "locator" => label} when is_binary(label) ->
            Query.index_words(acc, key, label, :word)

          _ ->
            acc
        end
      end)

    %{catalog | postings: postings}
  end

  defp with_runners(catalog, _), do: catalog

  @impl true
  def fetch(policy, access, pins, radius) do
    read(policy, access.scope, :pins, fn catalog ->
      with {:ok, rows} <- Catalog.fetch(catalog, access.binding, pins, radius),
           true <- Enum.all?(rows, &access.permit.(Evidence.ref(&1))) or {:error, :unauthorized},
           do: {:ok, rows}
    end)
  end

  @impl true
  def verify(policy, access, pairs) do
    read(policy, access.scope, :pins, fn catalog ->
      rows =
        for pair <- pairs,
            {:ok, [row]} <- [Catalog.fetch(catalog, access.binding, [pair], 0)],
            access.permit.(Evidence.ref(row)),
            do: row

      {:ok, rows}
    end)
  end

  @impl true
  def references(policy, access, origin) do
    read(policy, access.scope, :pins, fn catalog ->
      with {:ok, floor, refs} <- Catalog.references(catalog, access.binding, origin) do
        allowed = Map.new(refs, &permitted(&1, access.permit))
        {:ok, floor, allowed}
      end
    end)
  end

  defp permitted({id, rows}, permit) do
    if is_list(rows) and Enum.all?(rows, permit), do: {id, rows}, else: {id, :withheld}
  end

  # Full local inventory is a human operation. It returns identifiers only.
  @doc "Returns the inventory and metadata for a specific project binding."
  @spec inventory(policy :: map(), binding :: binary()) ::
          {:ok, [map()], map()} | {:error, term()}
  def inventory(%{operator: true} = policy, binding) do
    read(policy, policy.scope, :existing, fn catalog ->
      {:ok, q} = Query.new(%{from: -62_167_219_200}, [], @limit)
      rows = Catalog.candidates(catalog, binding, q)
      pins = Query.select(rows, q, fn _ -> true end)
      {:ok, pins, capacity(map_size(catalog.records))}
    end)
  end

  @doc "Reports capacity for the current number of stored records."
  @spec capacity(used :: non_neg_integer()) :: map()
  def capacity(used) do
    %{"history_used" => used, "history_remaining" => @limit - used}
  end

  defp read(%{scope: scope} = policy, scope, mode, fun) do
    with {:ok, journal, generation, catalog} <- snapshot(policy, mode),
         true <- ProjectMemory.current?(policy) or {:error, :unauthorized} do
      result = fun.(catalog)

      if Journal.generation(journal) == {:ok, generation} and ProjectMemory.current?(policy),
        do: result,
        else: {:error, :stale}
    end
  end

  defp read(_, _, _, _), do: {:error, :unauthorized}

  @doc "Reads a consistent view of the project store in the requested mode."
  @spec snapshot(policy :: map(), mode :: :existing | :pins) :: term()
  def snapshot(policy, mode) do
    locked(
      policy.directory,
      fn journal, catalog ->
        with {:ok, generation} <- Journal.generation(journal),
             do: {:ok, journal, generation, catalog}
      end,
      mode
    )
  end
end
