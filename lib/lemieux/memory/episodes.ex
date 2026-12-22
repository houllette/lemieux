defmodule Lemieux.Memory.Episodes do
  @moduledoc """
  A host-bound grant over approved history. The host authenticates the
  caller, starts its own backend and supplies committed entries. Creating
  a grant starts nothing. Keep it inside trusted code.

      {:ok, history} = Lemieux.Memory.Episodes.new(
        backend: {Lemieux.Memory.Episodes.Local, server},
        scope: scope,
        epoch: policy_version,
        authorize: &Host.authorize/2,
        ready: &Host.caught_up?/0
      )

  Only `:allow` authorizes an operation. The callback gets the action and
  either nil for a scope operation or a source reference for `:read`.
  Check current consent and the bound epoch. Rotate the epoch when a grant
  changes. Read callbacks may run during compaction and must never call
  back into the active session. For asynchronous capture, `:ready` must
  compare the subscriber's positions with independent committed positions.
  A synchronous writer may omit it. Use separate read and write grants.

  Scope, epoch, backend and limits come from the host. A query can only
  narrow that grant. A reference pins the collection and episode revisions
  as well as the exact approved occurrence. An expired or withdrawn
  replacement never makes its predecessor eligible again.
  """
  alias Lemieux.{Contract, Embeddings}
  alias Lemieux.Memory.Episodes.{Backend, Event, Evidence, Query, Semantic}

  @enforce_keys [:backend, :scope, :epoch, :authorize]
  @derive {Inspect, only: [:max_results, :max_bytes]}
  defstruct [
    :backend,
    :scope,
    :epoch,
    :authorize,
    :ready,
    :max_results,
    :max_bytes,
    :external,
    :tools
  ]

  @type t :: %__MODULE__{}
  @type source ::
          {String.t(), Lemieux.Entry.t(), map()}
          | {String.t(), Lemieux.Entry.t(), map(), non_neg_integer()}
  @type pin :: %{String.t() => term()}
  @type result :: :ok | {:error, term()}
  @options [
    :backend,
    :scope,
    :epoch,
    :authorize,
    :ready,
    max_results: 8,
    max_bytes: 65_536,
    external: false,
    tools: []
  ]

  @doc """
  Bind a backend, scope, epoch and authorization function. The grant
  accepts at most eight references and 65,536 encoded bytes per read.
  For external streams set `:external` to true. Explicitly list approved
  tool names in `:tools` to admit observations or verified outcomes.
  """
  @spec new(options :: keyword()) :: {:ok, t()} | {:error, :invalid_episode_grant}
  def new(options) do
    with true <- Keyword.keyword?(options),
         {:ok, opts} <- Keyword.validate(options, @options),
         {module, _} when is_atom(module) <- opts[:backend],
         true <- backend?(module),
         true <- Event.id?(opts[:scope]) and Event.id?(opts[:epoch]),
         true <- is_function(opts[:authorize], 2),
         true <- is_nil(opts[:ready]) or is_function(opts[:ready], 0),
         true <- opts[:max_results] in 1..8 and opts[:max_bytes] in 1..65_536,
         true <- is_boolean(opts[:external]) and Event.ids?(opts[:tools]) do
      {:ok, struct!(__MODULE__, opts)}
    else
      _ -> {:error, :invalid_episode_grant}
    end
  end

  defp backend?(module) do
    required = Backend.behaviour_info(:callbacks) -- Backend.behaviour_info(:optional_callbacks)

    Code.ensure_loaded?(module) and
      Enum.all?(required, fn {name, arity} ->
        function_exported?(module, name, arity)
      end)
  end

  @doc """
  Commit one episode revision. Supply `:id` and optionally `:task`, `:tags`,
  `:related` IDs, an `:outcome` reference, Unix-second `:expires_at` and
  `:supersedes` (up to eight earlier episode revision digests).

  Each of the one to eight ordered sources is an origin ID, a committed
  entry and a map with `:kind` and `:excerpt` (1–4,096 UTF-8 bytes). Optional
  `:range` is a zero-based byte offset and length. Keep longer material in
  the source collection. An additional `:locator` can name a timestamp.
  The subscriber supplies a fourth tuple element for physical position
  when projecting legacy transcripts without sequence numbers.
  Only an authored user span supports a `:decision`. A `:dialogue` span
  keeps its user or assistant attribution. An `:observation` or host-verified
  `:outcome` needs an allowed successful tool and a `:workspace_revision`.
  """
  @spec put(grant :: t(), attrs :: map(), sources :: [source()]) ::
          {:ok, String.t()} | {:error, term()}
  def put(grant, attrs, sources) do
    with {:ok, record} <- Event.build(grant, attrs, sources),
         :ok <- write(grant, {:put, record}) do
      {:ok, record["revision"]}
    end
  end

  @doc """
  Compute the revision of a proposed batch without reading or changing
  the collection. The host can record an approved predecessor's digest
  alongside its commit so a correction can arrive first. Supply exactly
  the same attributes, original entries and span order as for `put/3`.
  A computed digest alone proves neither admission nor permission to read.
  """
  @spec revision(grant :: t(), attrs :: map(), sources :: [source()]) ::
          {:ok, String.t()} | {:error, :invalid_episode}
  def revision(grant, attrs, sources) do
    with {:ok, record} <- Event.build(grant, attrs, sources), do: {:ok, record["revision"]}
  end

  @doc "Withdraw a revision and all its spans. Original transcripts retain their own lifecycle."
  @spec forget(grant :: t(), revision :: String.t()) :: result()
  def forget(grant, revision) do
    if Event.digest?(revision),
      do: write(grant, {:forget, revision}),
      else: {:error, :invalid_revision}
  end

  @doc """
  Retire sources through the given inclusive committed position per
  origin. Reject replay at or below the retained cutoff. A grouped
  revision retires as a unit.
  """
  @spec prune(grant :: t(), through :: map()) :: result()
  def prune(grant, through) do
    if is_map(through) and map_size(through) in 1..4096 and
         Enum.all?(through, fn {origin, pos} ->
           Event.id?(origin) and pos in 0..9_223_372_036_854_775_807
         end) do
      write(grant, {:prune, through})
    else
      {:error, :invalid_cutoff}
    end
  end

  @doc """
  Attach a derived search hint to the specified live episode revision.
  The revision pins every ordered source. The hint has its own digest and
  generator. Supply the previous hint digest when replacing one. Search
  never uses the hint as quoted evidence. If the hint copies the beginning
  of any source, it stays versioned but adds no search terms to the episode.
  A truncated word could otherwise match an unrelated passage.
  """
  @spec summarize(grant :: t(), revision :: String.t(), attrs :: map()) ::
          {:ok, String.t()} | {:error, term()}
  def summarize(grant, revision, %{text: text, generator: generator} = attrs)
      when is_binary(text) and byte_size(text) in 1..4096 do
    previous = attrs[:previous]

    if Event.digest?(revision) and Event.id?(generator) and String.valid?(text) and
         (is_nil(previous) or Event.digest?(previous)) do
      hint = %{
        "episode_revision" => revision,
        "generator" => generator,
        "text" => text,
        "previous" => previous
      }

      version = Contract.digest(hint)
      with :ok <- write(grant, {:summary, Map.put(hint, "revision", version)}), do: {:ok, version}
    else
      {:error, :invalid_summary}
    end
  end

  def summarize(_, _, _), do: {:error, :invalid_summary}

  defp write(%{backend: {module, state}} = grant, {action, _} = event) do
    with :ok <- allow(grant, action),
         :ok <- invoke(fn -> module.apply_event(state, grant.scope, event) end) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  @doc """
  Find references by `:text`, `:task`, `:id`, `:tags`, `:related`, `:kind` or
  inclusive Unix seconds `:from` and `:to`. At least one filter is required.
  The optional `:limit` narrows the grant. In `mode: :automatic`, weak text
  matches and competing episodes yield an empty list.

  To enrich explicit text searches, pass `:embedder` from `Lemieux.Embeddings`
  and authorize `:embed` on the grant. This permits disclosing the query
  and eligible excerpts to that encoder. See `Lemieux.Embeddings.local/2`
  for a loopback service. No model is installed or discovered. The
  optional `:timeout_ms` (1–10,000, default 150) limits this extra work.
  An unavailable encoder or unsupported backend falls back to a fresh
  word search. In `mode: :automatic` this function uses only words.

  A trusted host may provide `relationships: fn grant, query -> ... end`
  for a separate structured query with `:relation` (`:current`, `:lineage`,
  `:impact` or `:dependencies`), `:subject` and optional `:hops` (1–3).
  The callback must authorize the entire route and return `{:ok, pairs}`
  containing only "key" and "revision". Each pair is resolved against
  the current grant. Other filters cannot be silently dropped.
  """
  @spec search(grant :: t(), query :: map(), options :: keyword()) :: Backend.result()
  def search(grant, query, options \\ []) do
    with {:ok, query, sources} <- search_options(query, options, grant.max_results),
         :ok <- check(grant, :search),
         {:ok, rows} <- search_refs(grant, query, sources),
         :ok <- validate(grant, rows, query.limit, :search),
         :ok <- check(grant, :search) do
      {:ok, rows}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_evidence}
    end
  end

  defp search_options(query, options, limit) do
    with true <- Keyword.keyword?(options),
         {sources, opts} = Keyword.split(options, [:relationships, :embedder, :timeout_ms]),
         true <- is_nil(sources[:embedder]) or is_struct(sources[:embedder], Embeddings),
         true <- Keyword.get(sources, :timeout_ms, 150) in 1..10_000,
         {:ok, parsed} <- Query.new(query, opts, limit) do
      {:ok, parsed, sources}
    else
      _ -> {:error, :invalid_query}
    end
  end

  defp search_refs(grant, %{relationship: route, limit: limit}, opts) do
    callback = opts[:relationships]

    with true <- is_function(callback, 2) or {:error, :invalid_query},
         :ok <- check(grant, :fetch),
         {:ok, pairs} when length(pairs) <= limit <- invoke(fn -> callback.(grant, route) end),
         true <- Enum.all?(pairs, &(is_map(&1) and map_size(&1) == 2)),
         {:ok, sources} <- resolve(grant, pairs) do
      {:ok, Enum.map(sources, &Evidence.ref/1)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_evidence}
    end
  end

  defp search_refs(%{backend: {module, state}} = grant, query, opts) do
    with {:ok, ranked} <- semantic(grant, query, opts),
         {:ok, rows} <- invoke(fn -> module.search(state, access(grant), query) end) do
      Semantic.merge(rows, ranked, query.limit)
    end
  end

  defp semantic(%{backend: {module, _}} = grant, %{mode: :explicit, text: text} = query, opts)
       when is_binary(text) do
    if opts[:embedder] && function_exported?(module, :candidates, 3) do
      authorize = fn -> authorize_encoder(grant) end

      with {:ok, _} = result <- Semantic.rank(grant, query, opts, access(grant), authorize),
           :ok <- check(grant, :search),
           do: result
    else
      {:ok, []}
    end
  end

  defp semantic(_, _, _), do: {:ok, []}

  @doc false
  @spec embedding_access(grant :: t()) :: {:ok, map()} | {:error, term()}
  def embedding_access(grant) do
    with :ok <- authorize_encoder(grant), do: {:ok, access(grant)}
  end

  defp authorize_encoder(grant) do
    with :ok <- check(grant, :search), :ok <- check(grant, :fetch), do: check(grant, :embed)
  end

  defp resolve(_, []), do: {:ok, []}
  defp resolve(grant, pairs), do: fetch(grant, pairs)

  @doc """
  Expand the requested key and revision pairs in caller order. Pass
  the references from `search/3` or just their "key" and "revision".
  For one reference a `:radius` of 1–3 includes neighboring spans from
  the same revision. Any refusal withholds the entire batch.
  """
  @spec fetch(grant :: t(), refs :: [pin()], options :: keyword()) :: Backend.result()
  def fetch(%{backend: {module, state}} = grant, refs, options \\ []) do
    with true <- Keyword.keyword?(options),
         {:ok, opts} <- Keyword.validate(options, radius: 0),
         radius when radius in 0..3 <- opts[:radius],
         {:ok, pins} <- pins(refs, grant.max_results),
         true <- radius == 0 or length(pins) == 1,
         :ok <- check(grant, :fetch),
         {:ok, rows} <- invoke(fn -> module.fetch(state, access(grant), pins, radius) end),
         :ok <- validate(grant, rows, grant.max_results, :fetch),
         true <- matches?(refs, rows, radius) or {:error, :stale},
         :ok <- check(grant, :fetch) do
      {:ok, rows}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_query}
    end
  end

  defp pins(refs, limit) when length(refs) in 1..limit//1 do
    pairs =
      for %{"key" => k, "revision" => r} <- refs, Event.digest?(k), Event.digest?(r), do: {k, r}

    if length(Enum.uniq_by(pairs, &elem(&1, 0))) == length(refs), do: {:ok, pairs}, else: :error
  end

  defp pins(_, _), do: :error

  defp matches?(refs, rows, 0),
    do: length(refs) == length(rows) and Enum.zip_with(refs, rows, &matches_pin?/2) |> Enum.all?()

  defp matches?([pin], rows, radius) do
    case Enum.find(rows, &matches_pin?(pin, &1)) do
      nil ->
        false

      center ->
        first = max(0, center["offset"] - radius)
        last = min(center["count"] - 1, center["offset"] + radius)

        Enum.map(rows, & &1["offset"]) == Enum.to_list(first..last) and
          length(Enum.uniq_by(rows, &{&1["episode_revision"], &1["count"], &1["episode_id"]})) ==
            1
    end
  end

  defp matches_pin?(pin, row) when map_size(pin) == 2,
    do: pin == Map.take(row, ~w(key revision))

  defp matches_pin?(pin, row), do: pin == Evidence.ref(row)

  # Each entry is independently protected by the original fetch budget.
  # This private projection operation never returns a new quote. It lets
  # a disk backend verify all previously cited entries in one snapshot.
  @doc false
  @spec verified(grant :: t(), claims :: [pin()]) :: [pin()]
  def verified(_, []), do: []

  def verified(%{backend: {module, _}} = grant, claims) do
    if function_exported?(module, :verify, 3) do
      verify_batch(grant, claims)
    else
      for pin <- claims, {:ok, [row]} <- [fetch(grant, [pin])], do: Evidence.ref(row)
    end
  end

  defp verify_batch(%{backend: {module, state}} = grant, claims) do
    with {:ok, pairs} <- pins(claims, 128),
         :ok <- check(grant, :fetch),
         {:ok, rows} when length(rows) <= length(pairs) <-
           invoke(fn -> module.verify(state, access(grant), pairs) end),
         valid = verified_rows(grant, pairs, rows),
         :ok <- check(grant, :fetch) do
      valid
    else
      _ -> []
    end
  end

  defp verified_rows(grant, pairs, rows) do
    for %{"key" => key, "revision" => revision} = row <- rows,
        {key, revision} in pairs,
        validate(grant, [row], 1, :fetch) == :ok,
        do: Evidence.ref(row)
  end

  @doc false
  @spec references(grant :: t(), origin :: String.t()) ::
          {:ok, integer(), map()} | {:error, term()}
  def references(%{backend: {module, state}} = grant, origin) do
    with true <- Event.id?(origin),
         :ok <- check(grant, :references),
         {:ok, cutoff, refs} when is_map(refs) and cutoff in -1..9_223_372_036_854_775_807 <-
           invoke(fn -> module.references(state, access(grant), origin) end),
         true <- Enum.all?(refs, &reference?(&1, origin, access(grant))),
         :ok <- check(grant, :references) do
      {:ok, cutoff, refs}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_evidence}
    end
  end

  defp reference?({id, :withheld}, _, _), do: Event.id?(id)

  defp reference?({id, pins}, origin, access) when length(pins) in 1..8 do
    Enum.all?(pins, fn pin ->
      Evidence.valid_ref?(pin) and pin["entry_id"] == id and pin["session_id"] == origin and
        pin["collection"] == access.binding and access.permit.(pin)
    end)
  end

  defp reference?(_, _, _), do: false

  # An unavailable host adapter cannot turn into a successful empty read.
  # Callback exceptions and exits can contain private data.
  defp invoke(fun) do
    fun.()
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc false
  @spec binding_digest(grant :: t()) :: String.t()
  def binding_digest(grant), do: Contract.sha256(JSON.encode!([grant.scope, grant.epoch]))

  defp access(grant) do
    %{
      scope: grant.scope,
      binding: binding_digest(grant),
      permit: fn ref -> invoke(fn -> grant.authorize.(:read, ref) end) == :allow end
    }
  end

  defp check(grant, action) do
    with :ok <- allow(grant, action) do
      if is_nil(grant.ready) or invoke(grant.ready) == true,
        do: :ok,
        else: {:error, :capture_pending}
    end
  end

  defp allow(grant, action) do
    case invoke(fn -> grant.authorize.(action, nil) end) do
      :allow -> :ok
      {:error, :capture_pending} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  defp validate(grant, rows, limit, action) when length(rows) <= limit do
    access = access(grant)
    valid = if action == :search, do: &Evidence.valid_ref?/1, else: &Evidence.valid?/1

    cond do
      not Enum.all?(rows, &valid.(&1)) ->
        {:error, :invalid_evidence}

      Enum.uniq_by(rows, & &1["key"]) != rows ->
        {:error, :invalid_evidence}

      not Enum.all?(
        rows,
        &(&1["collection"] == access.binding and access.permit.(Evidence.ref(&1)))
      ) ->
        {:error, :unauthorized}

      byte_size(JSON.encode!(rows)) > grant.max_bytes ->
        {:error, :over_budget}

      true ->
        :ok
    end
  end

  defp validate(_, _, _, _), do: {:error, :invalid_evidence}
end
