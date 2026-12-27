defmodule Lemieux.Extensions.Continuity.EpisodeReader do
  @moduledoc false

  alias Lemieux.{Contract, Embeddings}
  alias Lemieux.Extensions.Continuity.EpisodeTool
  alias Lemieux.Extensions.{Retrieval, SourceMemory}
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Event
  alias Lemieux.Session

  @options [
    :reader,
    indexed_search: nil,
    search_timeout_ms: nil,
    embedder: nil,
    relationships: nil,
    trigger: nil,
    mode: :automatic,
    pins: []
  ]

  @doc "Validates the episode reader options or leaves reading disabled."
  @spec configure(options :: keyword() | nil) :: {:ok, map() | nil} | :error
  def configure(nil), do: {:ok, nil}

  def configure(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, config} <- Keyword.validate(opts, @options),
         true <- is_function(config[:reader], 1),
         true <- is_nil(config[:relationships]) or is_function(config[:relationships], 2),
         true <- is_nil(config[:embedder]) or is_struct(config[:embedder], Embeddings),
         true <- valid_index?(config),
         true <- config[:mode] in [:automatic, :tool, :both],
         true <- config[:mode] != :tool or config[:pins] == [],
         true <- valid_trigger?(config),
         true <- valid_pins?(config[:pins]) do
      {:ok, Map.new(config)}
    else
      _ -> :error
    end
  end

  defp valid_index?(config) do
    if is_nil(config[:indexed_search]) do
      is_nil(config[:search_timeout_ms])
    else
      is_function(config[:indexed_search], 3) and is_nil(config[:embedder]) and
        config[:search_timeout_ms] in 1..10_000 and config[:mode] in [:tool, :both]
    end
  end

  defp valid_trigger?(opts) do
    is_nil(opts[:trigger]) or
      (opts[:mode] != :tool and opts[:pins] == [] and is_function(opts[:trigger], 2))
  end

  defp valid_pins?(pins) when length(pins) <= 8 do
    Enum.all?(pins, fn
      %{"key" => key, "revision" => revision} -> Event.digest?(key) and Event.digest?(revision)
      _ -> false
    end)
  end

  defp valid_pins?(_), do: false

  @doc "Checks whether the configured reader allows automatic recall."
  @spec automatic?(config :: map() | nil) :: boolean()
  def automatic?(%{mode: mode}), do: mode in [:automatic, :both]
  def automatic?(_), do: false

  @doc "Builds the episode tools allowed by the continuity policy."
  @spec tools(policy :: map()) :: [struct()]
  def tools(%{episodes: %{mode: mode}} = policy) when mode in [:tool, :both],
    do: Enum.map([:search, :fetch], &tool(policy, &1))

  def tools(_), do: []

  @doc "Constructs the selected episode search or fetch tool."
  @spec tool(policy :: map(), operation :: :search | :fetch) :: struct()
  def tool(policy, operation) do
    config = Map.take(policy, [:authorize, :max_bytes, :timeout_ms])
    sources = Map.take(policy.episodes, [:reader, :relationships, :embedder, :indexed_search])
    search_timeout = policy.episodes.search_timeout_ms

    config =
      if operation == :search and not is_nil(search_timeout),
        do: %{config | timeout_ms: search_timeout},
        else: config

    %EpisodeTool{operation: operation, config: Map.merge(config, sources)}
  end

  @doc "Checks for conflicting history before using a proposed answer."
  @spec uncontested(text :: String.t(), context :: map(), policy :: map()) ::
          :ok | :deny | {:error, term()}
  def uncontested(text, ctx, policy) do
    query = %{text: text}
    args = EpisodeTool.arguments(query)

    with true <- Retrieval.permitted?(tool(policy, :search), args, ctx),
         {:ok, grant} <- reader(policy.episodes.reader, ctx.session_id),
         # A visible decision can veto a competing quote without becoming
         # eligible for automatic insertion. A clear removes that veto.
         eligible = earlier(grant, checkpoints(ctx, policy), policy.visible),
         {:ok, []} <- search(eligible, query, policy) do
      :ok
    else
      {:ok, _} -> {:error, :conflict}
      false -> :deny
      error -> error
    end
  end

  @doc "Resolves an episode selection for the supplied intent and namespace."
  @spec select(intent :: term(), context :: map(), policy :: map(), namespace :: String.t()) ::
          term()
  def select(:explicit, ctx, policy, _) do
    with {:ok, grant} <- reader(policy.episodes.reader, ctx.session_id) do
      selection(policy.episodes.pins, grant, {nil, nil}, ctx, policy)
    end
  end

  def select(filters, ctx, policy, namespace) when is_map(filters) do
    args = EpisodeTool.arguments(filters)

    with true <- automatic?(policy.episodes),
         true <- Retrieval.permitted?(tool(policy, :search), args, ctx),
         {:ok, grant} <- reader(policy.episodes.reader, ctx.session_id),
         digest = Contract.digest(args),
         {:ok, pins} <-
           shortlist(checkpoints(ctx, policy), grant, namespace, filters, digest, policy) do
      route = if Map.has_key?(filters, :relation), do: filters
      selection(pins, grant, {digest, route}, ctx, policy)
    else
      false -> :deny
      other -> other
    end
  end

  def select(_, _, _, _), do: :skip

  # Even if ranking would now prefer another episode, a retry may only
  # resolve the prior dispatch's pins under the same task restrictions.
  defp shortlist(%{retry: %{}} = ctx, _, namespace, _, digest, _) do
    case SourceMemory.receipt(ctx.session, namespace) do
      {:ok, %{"query_sha256" => ^digest, "sources" => [_ | _] = pins}} -> {:ok, pins}
      _ -> {:error, :stale}
    end
  end

  defp shortlist(ctx, grant, _, query, _, policy) do
    search(earlier(grant, ctx), query, policy)
  end

  defp search(grant, query, policy) do
    Episodes.search(grant, query, mode: :automatic, relationships: policy.episodes.relationships)
  end

  @doc "Builds a selection from pinned episodes under the reader's grant."
  @spec selection(
          pins :: list(),
          grant :: Episodes.t(),
          route :: tuple(),
          context :: map(),
          policy :: map()
        ) :: term()
  def selection([], _, _, _, _), do: :skip

  def selection(pins, grant, {digest, route}, ctx, policy) do
    fetch = tool(policy, :fetch)

    with true <-
           Enum.all?(pins, &Retrieval.permitted?(fetch, Map.take(&1, ~w(key revision)), ctx)),
         {:ok, keys, versions} <- Retrieval.pins(pins) do
      selected = %{
        pins: pins,
        query_sha256: digest,
        route: route,
        via: if(route, do: "graph", else: "episode"),
        backend: grant.backend,
        collection: Episodes.binding_digest(grant),
        binding: ctx.recall_grant
      }

      {:ok, keys, versions, selected}
    else
      _ -> :deny
    end
  end

  @doc "Looks up a selection in the authorized scope."
  @spec lookup(policy :: map(), context :: map(), scope :: String.t(), selected :: map()) ::
          term()
  def lookup(policy, ctx, scope, selected) do
    reader = policy.episodes.reader
    id = ctx.session_id

    with {:ok, grant} <- reader(reader, id),
         true <- grant.backend === selected.backend,
         true <- Episodes.binding_digest(grant) == selected.collection,
         restricted = earlier(grant, checkpoints(ctx, policy)),
         :ok <- confirm_route(restricted, selected, policy),
         {:ok, rows} <- Episodes.fetch(restricted, selected.pins),
         :ok <- current(reader, id, grant),
         true <- policy.authorize.(id) == selected.binding do
      {:ok, Enum.map(rows, &Map.put(&1, "scope", scope))}
    else
      false -> {:error, :stale}
      error -> error
    end
  end

  # Even unchanged destinations can become unreachable via a withdrawn
  # edge. Verify the entire route again, including on provider retries.
  defp confirm_route(_, %{route: nil}, _), do: :ok

  defp confirm_route(grant, selected, policy) do
    with {:ok, candidates} <- search(grant, selected.route, policy) do
      if pairs(candidates) == pairs(selected.pins), do: :ok, else: {:error, :stale}
    end
  end

  defp pairs(rows), do: Enum.map(rows, &Map.take(&1, ~w(key revision)))

  @doc "Obtains and validates a reader grant for the requested identity."
  @spec reader(callback :: function(), id :: String.t()) :: {:ok, Episodes.t()} | {:error, atom()}
  def reader(callback, id) do
    case callback.(id) do
      {:ok, %Episodes{} = grant} -> {:ok, grant}
      {:error, :capture_pending} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  @doc "Checks whether the reader still grants the previously issued access."
  @spec current(callback :: function(), id :: String.t(), previous :: Episodes.t()) ::
          :ok | {:error, atom()}
  def current(callback, id, previous) do
    with {:ok, grant} <- reader(callback, id) do
      if grant.backend === previous.backend and
           Episodes.binding_digest(grant) == Episodes.binding_digest(previous),
         do: :ok,
         else: {:error, :stale}
    end
  end

  defp checkpoints(ctx, %{focus: :local}), do: Map.put(ctx, :local_checkpoints, true)
  defp checkpoints(ctx, _), do: ctx

  # Same-session evidence still needs proof of a real cut. A child cannot
  # bypass that check by treating a copied prefix as an independent origin.
  @doc "Restricts the reader to earlier episodes for the current context."
  @spec earlier(grant :: Episodes.t(), context :: map()) :: Episodes.t()
  def earlier(grant, ctx), do: earlier(grant, ctx, MapSet.new())

  @doc "Restricts the reader to earlier episodes within the visible set."
  @spec earlier(grant :: Episodes.t(), context :: map(), visible :: MapSet.t()) :: Episodes.t()
  def earlier(grant, ctx, visible) do
    excluded = MapSet.new(Session.fork_origins(ctx.session))
    local? = ctx[:local_checkpoints] == true

    summarized =
      if local?,
        do: MapSet.new(Session.summarized_entry_ids(ctx.session, :all)),
        else: MapSet.new()

    id = ctx.session_id

    %{
      grant
      | authorize: fn
          :read, pin ->
            cond do
              MapSet.member?(excluded, pin["session_id"]) ->
                :deny

              pin["session_id"] != id ->
                grant.authorize.(:read, pin)

              local? and pin["event"] == "decision" and
                  (MapSet.member?(visible, pin["entry_id"]) or
                     MapSet.member?(summarized, pin["entry_id"])) ->
                grant.authorize.(:read, pin)

              true ->
                :deny
            end

          action, nil ->
            grant.authorize.(action, nil)
        end
    }
  end
end
