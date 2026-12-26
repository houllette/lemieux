defmodule Lemieux.Memory.Episodes.Local do
  @moduledoc """
  Host-supervised reference collection for one scope. Supply `:scope`
  and optionally `:name` and `:max_records` (default 4,096, including
  withdrawn revisions). The caller owns its lifetime.

  Without `:path`, the collection lives only in memory. On Unix, give
  each scope a dedicated private local directory to keep a journal.
  One writer holds the directory lock. A commit syncs the approved
  batches, then atomically replaces the manifest of their digests,
  correction edges and cutoffs. A restart verifies every batch before
  admitting reads and rebuilds the word index. Missing or corrupt data
  stops startup. This protects against a killed process. Directory
  durability after power loss depends on the filesystem. Keep the
  directory and backups under host control. Do not modify a running
  store, reuse a path for other data or restore a pre-withdrawal backup.

  Writes are serialized. Reads check their generation after running the
  host's per-source policy. A concurrent correction or withdrawal withholds
  the result even if its text happens to be unchanged.
  """
  use GenServer
  @behaviour Lemieux.Memory.Episodes.Backend

  alias Lemieux.Memory.Episodes.{Catalog, Event, Evidence, Journal, Query}

  @doc "Starts the local episode store with the supplied policy and storage options."
  @spec start_link(options :: keyword()) :: GenServer.on_start()
  def start_link(options) do
    {opts, config} = Keyword.split(options, [:name])
    GenServer.start_link(__MODULE__, config, opts)
  end

  @impl true
  def init(options) do
    with {:ok, opts} <- Keyword.validate(options, [:scope, :path, max_records: 4096]),
         true <- Event.id?(opts[:scope]),
         true <- opts[:max_records] in 1..65_536,
         {:ok, journal, catalog} <- Journal.open(opts[:path], opts[:scope], opts[:max_records]) do
      {:ok,
       %{
         scope: opts[:scope],
         limit: opts[:max_records],
         catalog: catalog,
         journal: journal,
         generation: make_ref()
       }}
    else
      {:error, reason} -> {:stop, reason}
      _ -> {:stop, :invalid_episode_store}
    end
  end

  @impl true
  def terminate(_, state), do: Journal.close(state.journal)

  @impl true
  def apply_event(server, scope, event),
    do: GenServer.call(server, {:write, scope, event}, :infinity)

  @impl true
  def search(server, access, query) do
    read(server, access, {:search, query}, fn candidates ->
      {:ok, Query.select(candidates, query, access.permit)}
    end)
  end

  @impl true
  def candidates(state, access, query), do: search(state, access, query)

  @impl true
  def fetch(server, access, pins, radius) do
    read(server, access, {:fetch, pins, radius}, fn
      {:ok, rows} ->
        if Enum.all?(rows, &access.permit.(Evidence.ref(&1))),
          do: {:ok, rows},
          else: {:error, :unauthorized}

      error ->
        error
    end)
  end

  @impl true
  def verify(server, access, pairs) do
    read(server, access, {:verify, pairs}, fn rows ->
      {:ok, Enum.filter(rows, &access.permit.(Evidence.ref(&1)))}
    end)
  end

  @impl true
  def references(server, access, origin) do
    read(server, access, {:references, origin}, fn {:ok, floor, refs} ->
      allowed = Map.new(refs, fn {id, rows} -> {id, permitted(rows, access.permit)} end)
      {:ok, floor, allowed}
    end)
  end

  defp permitted(rows, permit) do
    if is_list(rows) and Enum.all?(rows, permit), do: rows, else: :withheld
  end

  defp read(server, access, op, project) do
    with {:ok, generation, data} <-
           GenServer.call(server, {:read, access.scope, access.binding, op}) do
      result = project.(data)
      if GenServer.call(server, :generation) == generation, do: result, else: {:error, :stale}
    end
  end

  @impl true
  def handle_call(:generation, _, state), do: {:reply, state.generation, state}

  def handle_call({:write, scope, event}, _, %{scope: scope} = state) do
    case Catalog.change(state.catalog, event, state.limit) do
      {:ok, catalog} when catalog == state.catalog -> {:reply, :ok, state}
      {:ok, catalog} -> commit(state, catalog)
      error -> {:reply, error, state}
    end
  end

  def handle_call({:read, scope, binding, op}, _, %{scope: scope} = state) do
    data = lookup(state.catalog, binding, op)
    {:reply, {:ok, state.generation, data}, state}
  end

  def handle_call(_, _, state), do: {:reply, {:error, :unauthorized}, state}

  defp commit(state, catalog) do
    case Journal.commit(state.journal, state.catalog, catalog) do
      {:ok, journal} ->
        {:reply, :ok, %{state | journal: journal, catalog: catalog, generation: make_ref()}}

      error ->
        {:reply, error, state}
    end
  end

  defp lookup(catalog, binding, {:search, query}), do: Catalog.candidates(catalog, binding, query)

  defp lookup(catalog, binding, {:fetch, pins, radius}),
    do: Catalog.fetch(catalog, binding, pins, radius)

  defp lookup(catalog, binding, {:verify, pairs}) do
    for pair <- pairs,
        {:ok, [row]} <- [Catalog.fetch(catalog, binding, [pair], 0)],
        do: row
  end

  defp lookup(catalog, binding, {:references, origin}),
    do: Catalog.references(catalog, binding, origin)
end
