defmodule Lemieux.Memory.Episodes.Local do
  @moduledoc """
  Host-supervised reference collection for one scope. A new server starts
  empty. Supply `:scope` and optionally `:name` and `:max_records` (default
  4,096, including withdrawn revisions). The caller owns its lifetime.

  Writes are serialized. Reads check their generation after running the
  host's per-source policy. A concurrent correction or withdrawal withholds
  the result even if its text happens to be unchanged.
  """
  use GenServer
  @behaviour Lemieux.Memory.Episodes.Backend

  alias Lemieux.Memory.Episodes.{Catalog, Event, Evidence, Query}

  @spec start_link(options :: keyword()) :: GenServer.on_start()
  def start_link(options) do
    {opts, config} = Keyword.split(options, [:name])
    GenServer.start_link(__MODULE__, config, opts)
  end

  @impl true
  def init(options) do
    with {:ok, opts} <- Keyword.validate(options, [:scope, max_records: 4096]),
         true <- Event.id?(opts[:scope]),
         true <- opts[:max_records] in 1..65_536 do
      {:ok,
       %{
         scope: opts[:scope],
         limit: opts[:max_records],
         catalog: %Catalog{},
         generation: make_ref()
       }}
    else
      _ -> {:stop, :invalid_episode_store}
    end
  end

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
      {:ok, catalog} -> {:reply, :ok, %{state | catalog: catalog, generation: make_ref()}}
      error -> {:reply, error, state}
    end
  end

  def handle_call({:read, scope, binding, op}, _, %{scope: scope} = state) do
    data = lookup(state.catalog, binding, op)
    {:reply, {:ok, state.generation, data}, state}
  end

  def handle_call(_, _, state), do: {:reply, {:error, :unauthorized}, state}

  defp lookup(catalog, binding, {:search, query}), do: Catalog.candidates(catalog, binding, query)

  defp lookup(catalog, binding, {:fetch, pins, radius}),
    do: Catalog.fetch(catalog, binding, pins, radius)

  defp lookup(catalog, binding, {:references, origin}),
    do: Catalog.references(catalog, binding, origin)
end
