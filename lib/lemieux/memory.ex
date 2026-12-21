defmodule Lemieux.Memory do
  @moduledoc """
  A host grant for cited decisions. No processes start when a grant is created.
  Bind a session to its running process or choose a durable project, principal
  or agent identity under a private host directory. Derive identity from the
  authenticated caller, including the tenant and workspace where appropriate.
  The tuple tag is part of the partition. Keep the grant inside trusted code.

  The optional authorization callback receives an action, key and proposed
  source ({session_id, entry} on record, nil otherwise). Only :allow grants
  access. :list, :status and :prune use nil keys and cover the entire scope.
  Listing also checks :recall on each key. Only give :status and :prune to
  callers entitled to see counts and manage retention across that scope.

  Use record/3 with approved, committed entries from the originating transcript.
  Hosts own verification of commitment and consent. The bundled extension also
  checks the dispatched source. Supply :ttl_seconds to bound the life of new
  records relative to the source timestamp. Read grants never extend that life.

  To admit reviewed episode citations, use `Lemieux.Memory.Promotion.open/2`.
  Keep its returned grant for all access to that scope. It checks links before
  disclosing text, including to search, and admits new records only by approval.
  """
  alias Lemieux.{Contract, Entry, Session}
  alias Lemieux.Extensions.AgentMemory.{Receipt, Storage}
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Memory.{Promotion, Search}

  @enforce_keys [:target, :scope, :access]
  defstruct [:target, :scope, :access, :authorize, :ttl_seconds, :promotion]

  @type t :: %__MODULE__{
          target: Storage.target(),
          scope: String.t(),
          access: :read_only | :read_write,
          authorize: authorizer() | nil,
          promotion: map() | nil,
          ttl_seconds: pos_integer() | nil
        }
  @type source :: {String.t(), Entry.t()}
  @type action :: :recall | :list | :record | :forget | :status | :prune
  @type authorizer :: (action(), String.t() | nil, source() | nil -> :allow | :deny)

  @doc """
  Opens a grant. Pass scope: {:session, pid} or a directory or
  a `Lemieux.Memory.Backend` and a scope of
  {:project | :principal | :agent, identity}. Access defaults to :read_write.
  """
  @spec new(options :: keyword()) :: {:ok, t()} | {:error, term()}
  def new(options) do
    with {:ok, opts} <-
           Keyword.validate(options, [
             :scope,
             :directory,
             :backend,
             :authorize,
             :ttl_seconds,
             access: :read_write
           ]),
         true <- opts[:access] in [:read_only, :read_write],
         true <- is_nil(opts[:authorize]) or is_function(opts[:authorize], 3),
         true <- is_nil(opts[:ttl_seconds]) or opts[:ttl_seconds] in 1..315_360_000,
         {:ok, target, scope} <- resolve(opts[:scope], opts[:directory], opts[:backend]) do
      {:ok,
       %__MODULE__{
         target: target,
         scope: scope,
         access: opts[:access],
         authorize: opts[:authorize],
         ttl_seconds: opts[:ttl_seconds]
       }}
    else
      _ -> {:error, :invalid_memory_grant}
    end
  end

  defp resolve({:session, pid} = target, nil, nil) when is_pid(pid),
    do: {:ok, target, Session.id(pid)}

  defp resolve({kind, id}, directory, backend)
       when kind in [:project, :principal, :agent] and is_binary(id) and byte_size(id) in 1..4096 do
    if String.valid?(id) do
      scope = Contract.sha256(JSON.encode!([kind, id]))
      durable(directory, backend, scope)
    end
  end

  defp resolve(_, _, _), do: :error

  defp durable(directory, nil, scope) when is_binary(directory) do
    if Path.type(directory) == :absolute and Index.disk_supported?(),
      do: {:ok, {:project, Path.join(directory, scope)}, scope}
  end

  defp durable(nil, {module, _} = backend, scope) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :transact, 3),
      do: {:ok, {:backend, backend, scope}, scope}
  end

  defp durable(_, _, _), do: :error

  @doc "The opaque scope identifier for a SourceMemory authorization and lookup callback."
  @spec scope(memory :: t()) :: String.t()
  def scope(memory), do: memory.scope

  @doc false
  @spec local(target :: Storage.target(), scope :: String.t(), access :: atom()) :: t()
  def local(target, scope, access), do: %__MODULE__{target: target, scope: scope, access: access}

  @doc "Records an original quote. A correction needs :previous_entry_id."
  @spec record(memory :: t(), source :: source(), attrs :: map()) ::
          {:ok, map()} | {:error, term()}
  def record(%{promotion: %{}}, _, _), do: {:error, :promotion_required}

  def record(memory, {id, %Entry{} = entry} = source, %{key: key, excerpt: text} = attrs) do
    with :ok <- allowed(memory, :record, key, source),
         {:ok, row} <-
           Storage.put(
             memory.target,
             id,
             entry,
             key,
             text,
             attrs[:previous_entry_id],
             memory.ttl_seconds
           ) do
      {:ok, scoped(memory, row)}
    end
  end

  def record(_, _, _), do: {:error, :invalid_source}

  @doc false
  @spec authorize_record(memory :: t(), key :: String.t(), source :: source()) ::
          :ok | {:error, term()}
  def authorize_record(memory, key, source), do: allowed(memory, :record, key, source)

  @doc "Resolves one to eight authorized keys in order, as a single batch."
  @spec recall(memory :: t(), keys :: [String.t()]) :: {:ok, [map()]} | {:error, term()}
  def recall(%{promotion: %{}} = memory, keys), do: Promotion.read(memory, {:recall, keys})

  def recall(memory, keys) when is_list(keys) and length(keys) in 1..8 do
    cond do
      not Enum.all?(keys, &Storage.valid_key?/1) or Enum.uniq(keys) != keys ->
        {:error, :invalid_key}

      not Enum.all?(keys, &(allowed(memory, :recall, &1) == :ok)) ->
        {:error, :unauthorized}

      true ->
        with {:ok, rows} <- Storage.lookup(memory.target, keys),
             do: {:ok, Enum.map(rows, &scoped(memory, &1))}
    end
  end

  def recall(_, _), do: {:error, :invalid_key}

  @doc """
  Searches authorized, current keys and excerpts. Checks :list and per-key
  :recall before ranking, then reads the selected revisions again. Returns
  up to :limit rows (default three, maximum eight) or an empty list.

  The default is a local Unicode word search. Passing an :embedder grants
  it access to the query and readable records. Hybrid search ranks by
  word coverage plus cosine similarity. A semantic-only result must meet
  :min_score (default 0.30).
  A literal key wins without embedding. The whole operation shares one
  :timeout_ms budget (default 150, maximum 10,000).
  """
  @spec search(memory :: t(), query :: String.t(), options :: keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def search(memory, query, options \\ []), do: Search.run(memory, query, options)

  @doc """
  Normalizes text into the terms used for word matching, in input order.

  Use these to query a lexical index from a memory extension. Common
  English words are omitted so a match on "the" alone cannot trigger
  recall. Pass the original approved text to a semantic encoder.
  """
  @spec search_terms(text :: String.t()) :: [String.t()]
  defdelegate search_terms(text), to: Search, as: :terms

  @doc "Lists current records the caller may read, in key order."
  @spec list(memory :: t()) :: {:ok, [map()]} | {:error, term()}
  def list(%{promotion: %{}} = memory), do: Promotion.read(memory, :list)

  def list(memory) do
    with :ok <- allowed(memory, :list, nil), {:ok, rows} <- Storage.list(memory.target) do
      {:ok,
       for(row <- rows, allowed(memory, :recall, row["key"]) == :ok, do: scoped(memory, row))}
    end
  end

  # Recheck a previously authorized batch without a second, non-atomic
  # read. The caller must compare the complete live inventory separately
  # under the writer lock, including keys absent from this list.
  @doc false
  @spec authorize_list(memory :: t(), rows :: [map()]) :: :ok | {:error, :unauthorized}
  def authorize_list(memory, rows) do
    with :ok <- allowed(memory, :list, nil) do
      if Enum.all?(rows, &(allowed(memory, :recall, &1["key"]) == :ok)),
        do: :ok,
        else: {:error, :unauthorized}
    end
  end

  @doc "Withdraws the current record only if its source still matches."
  @spec forget(memory :: t(), key :: String.t(), entry_id :: String.t()) :: :ok | {:error, term()}
  def forget(%{promotion: %{}} = memory, key, entry_id),
    do: Promotion.withdraw(memory, &forget(&1, key, entry_id))

  def forget(memory, key, entry_id) do
    with :ok <- allowed(memory, :forget, key), do: Storage.forget(memory.target, key, entry_id)
  end

  @doc false
  @spec authorize_review(memory :: t(), row :: map(), peer :: map() | nil) ::
          :ok | {:error, term()}
  def authorize_review(memory, row, peer) do
    with :ok <- allowed(memory, :recall, row["key"]),
         :ok <- if(peer, do: allowed(memory, :recall, peer["key"]), else: :ok),
         do: allowed(memory, :forget, row["key"])
  end

  @doc "Inspects scope-wide capacity, withdrawals and expiry."
  @spec status(memory :: t()) :: {:ok, map()} | {:error, term()}
  def status(memory) do
    with :ok <- allowed(memory, :status, nil), do: Storage.status(memory.target)
  end

  @doc "Retires pre-cutoff sources and frees expired or withdrawn records across this scope."
  @spec prune(memory :: t()) :: :ok | {:error, term()}
  def prune(%{promotion: %{}} = memory), do: Promotion.withdraw(memory, &prune/1)

  def prune(memory) do
    with :ok <- allowed(memory, :prune, nil), do: Storage.prune(memory.target)
  end

  @doc "Checks a preparation receipt against its exact dispatched request, including after a retry."
  @spec receipt(session :: Session.session(), request_id :: String.t(), namespace :: String.t()) ::
          {:ok, map()} | {:error, :not_found}
  def receipt(session, request_id, namespace \\ "agent_memory.recall")
      when is_binary(request_id) do
    entries = Session.snapshot(session).entries

    match =
      Enum.find(entries, fn entry ->
        entry.type == :extension_state and entry.payload["namespace"] == namespace and
          get_in(entry.payload, ["value", "request_id"]) == request_id
      end)

    if match,
      do: {:ok, Receipt.verify(match.payload["value"], entries)},
      else: {:error, :not_found}
  end

  defp scoped(memory, row), do: Map.put(row, "scope", memory.scope)
  defp allowed(memory, action, key, source \\ nil)

  defp allowed(%{access: :read_only}, action, _, _) when action in [:record, :forget, :prune],
    do: {:error, :read_only}

  defp allowed(%{authorize: nil}, _, _, _), do: :ok

  defp allowed(memory, action, key, source) do
    if memory.authorize.(action, key, source) == :allow, do: :ok, else: {:error, :unauthorized}
  end
end
