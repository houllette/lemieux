defmodule Lemieux.Extensions.Knowledge do
  @moduledoc """
  Mounts a read-only knowledge source as two tools, request-local evidence,
  or both. See Lemieux.Extensions.Knowledge.Source for the backend contract.

  Supply :source as {module, state} for one corpus, :scope as its opaque ID,
  :epoch as the policy revision and :authorize as a function of the live
  context. Only :allow grants access to the entire bound corpus. Use a new
  scope or epoch on changes to identity, access, redaction or ranking. A
  backend must enforce this boundary before searching. The host supervises
  it and owns ingestion, model consent, billing and retention.

  :retrieval defaults to :tool. :automatic and :both explicitly authorize
  searching a new user task and sending cited excerpts in the model request.
  Automatic access passes ordinary tool policy and rechecks current bytes
  on retry. Use :max_results (1..8), :max_bytes (1..65536) and :timeout_ms
  (1..10000) to bound results, encoded input and work. A tool result becomes
  transcript history. Automatic evidence lives only on the current request.
  """
  @behaviour Lemieux.Extension

  alias Lemieux.Contract
  alias Lemieux.Extensions.Knowledge.{Reader, Tool}
  alias Lemieux.Extensions.{Retrieval, SourceMemory}
  alias Lemieux.Harness
  alias Lemieux.RepositoryContext.Worker

  @namespace "knowledge"
  @options [
    :source,
    :authorize,
    :scope,
    :epoch,
    retrieval: :tool,
    max_results: 3,
    max_bytes: 8192,
    timeout_ms: 1500
  ]

  @impl true
  def init(opts) do
    with {:ok, opts} <- Keyword.validate(opts, @options),
         {module, _} when is_atom(module) <- opts[:source],
         true <-
           Code.ensure_loaded?(module) and function_exported?(module, :search, 3) and
             function_exported?(module, :fetch, 2),
         true <- Reader.text?(opts[:scope], 256) and Reader.text?(opts[:epoch], 256),
         true <- is_function(opts[:authorize], 1),
         true <- opts[:retrieval] in [:tool, :automatic, :both] and valid_limits?(opts) do
      # A fetch pin must expire on policy rotation even when both the
      # collection name and the chunk bytes happen to be unchanged.
      scope = Contract.digest(%{"scope" => opts[:scope], "epoch" => opts[:epoch]})
      {:ok, Map.put(Map.new(opts), :scope, scope)}
    else
      _ -> {:error, :invalid_knowledge_configuration}
    end
  end

  defp valid_limits?(opts),
    do:
      opts[:max_results] in 1..8 and opts[:max_bytes] in 1..65_536 and
        opts[:timeout_ms] in 1..10_000

  @impl true
  def describe(config),
    do:
      Map.new([:retrieval, :max_results, :max_bytes, :timeout_ms], fn key ->
        value = Map.fetch!(config, key)
        {Atom.to_string(key), if(is_atom(value), do: Atom.to_string(value), else: value)}
      end)

  @impl true
  def apply(harness, config) do
    equipped =
      if config.retrieval == :automatic,
        do: harness,
        else: Harness.update_tools(harness, &(&1 ++ tools(config)))

    if config.retrieval == :tool do
      equipped
    else
      Harness.append_hooks(equipped, prepare_next_turn: &prepare(&1, &2, config))
    end
  end

  @doc "The configured pair of search and fetch tools for a trusted host."
  @spec tools(config :: map()) :: [struct()]
  def tools(config), do: for(op <- [:search, :fetch], do: %Tool{operation: op, config: config})

  @doc """
  Executes a configured tool under its bound grant. Hosts outside a Lemieux
  session (such as an MCP server) supply their own authenticated context and
  tool policy. Only pass tools from tools/1, never caller-provided state.
  """
  @spec call(tool :: struct(), args :: map(), context :: map()) :: {:ok, map()} | {:error, atom()}
  def call(%Tool{} = tool, args, ctx) do
    case Worker.run(fn -> Reader.perform(tool, args, ctx) end, tool.config.timeout_ms) do
      {:ok, {:error, :source_failed}} -> {:error, :unavailable}
      {:ok, outcome} -> outcome
      {:error, :timeout} -> {:error, :timeout}
      _ -> {:error, :unavailable}
    end
  end

  defp prepare(request, ctx, config) do
    [search, fetch] = tools(config)

    if eligible?(request, ctx, config) do
      SourceMemory.prepare(request, ctx,
        namespace: @namespace,
        max_bytes: config.max_bytes,
        timeout_ms: config.timeout_ms,
        select: fn trigger, context -> select(trigger, context, search, fetch) end,
        authorize: fn context ->
          if Reader.authorized?(config, context),
            do: {:ok, config.scope, config.epoch, nil},
            else: :deny
        end,
        lookup: fn _, keys, nil -> Reader.fetch(config, keys, ctx) end
      )
    else
      {:ok, request}
    end
  end

  defp eligible?(request, ctx, config) do
    Retrieval.ordinary_turn?(ctx) and
      (config.retrieval == :automatic or Enum.all?(tools(config), &(&1 in request.tools)))
  end

  defp select(trigger, ctx, search, fetch) do
    with {:ok, query} <- Retrieval.query(trigger, ctx),
         true <- Retrieval.permitted?(search, %{"query" => query}, ctx),
         {:ok, keys, revisions} = pins <- candidates(ctx, search.config, query),
         true <- permitted?(fetch, ctx, keys, revisions) do
      pins
    else
      false -> :deny
      other -> other
    end
  end

  defp permitted?(fetch, ctx, keys, revisions) do
    Enum.all?(Enum.zip(keys, revisions), fn {key, revision} ->
      Retrieval.permitted?(fetch, %{"key" => key, "revision" => revision}, ctx)
    end)
  end

  defp candidates(%{retry: %{}} = ctx, _, _), do: Retrieval.previous(ctx, @namespace)

  defp candidates(ctx, config, query) do
    with {:ok, rows} <- Reader.search(config, query, ctx), do: Retrieval.pins(rows)
  end
end
