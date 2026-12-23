defmodule Lemieux.CLI.ProjectMemory.Search do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory

  alias Lemieux.CLI.ProjectMemory.{
    Capture,
    Corroboration,
    Encoder,
    Index,
    Ranking,
    Snapshot,
    Store,
    Vectors
  }

  alias Lemieux.Memory
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.{Evidence, Query, Semantic}
  alias Lemieux.Session

  @type result :: {:ok, [map()], atom() | nil} | {:error, term()}

  @doc "Searches the project under interactive or operator authority."
  @spec project(encoder :: Encoder.t(), query :: String.t(), caller :: :operator | :interactive) ::
          result()
  def project(encoder, query, caller) do
    with {:ok, request} <- request(encoder, query, caller), do: run(request)
  end

  @doc "Builds a search request for the caller and resolved encoder."
  @spec request(encoder :: Encoder.t(), query :: String.t(), caller :: atom()) ::
          {:ok, map()} | {:error, term()}
  def request(encoder, query, caller) do
    with {:ok, grant} <- ProjectMemory.grant(encoder.policy, :read, true) do
      {:ok,
       %{
         encoder: encoder,
         caller: caller,
         memory: ProjectMemory.decisions(encoder.policy),
         history: grant,
         filters: %{text: query},
         limit: 8
       }}
    end
  end

  @doc "Searches decision keys within a matching project scope."
  @spec keys(encoder :: Encoder.t(), memory :: Memory.t(), query :: String.t()) :: result()
  def keys(
        %{policy: %{directory: dir, scope: scope}} = encoder,
        %{target: {:project, dir}, scope: scope} = memory,
        query
      ) do
    run(%{
      encoder: encoder,
      caller: :keys,
      memory: memory,
      history: nil,
      filters: %{text: query},
      limit: 3
    })
  end

  def keys(_, _, _), do: {:error, :unauthorized}

  @doc "Searches the history allowed by an episode grant and filters."
  @spec history(encoder :: Encoder.t(), grant :: Episodes.t(), filters :: map()) :: result()
  def history(
        %{policy: %{directory: dir, scope: scope, epoch: epoch}} = encoder,
        %{backend: {Store, %{directory: dir}}, scope: scope, epoch: epoch} = grant,
        filters
      ) do
    run(%{
      encoder: encoder,
      caller: :history,
      memory: nil,
      history: grant,
      filters: filters,
      limit: grant.max_results
    })
  end

  def history(_, _, _), do: {:error, :unauthorized}

  defp run(request) do
    with {:ok, query} <- Query.new(request.filters, [], request.limit), do: run(request, query)
  end

  defp run(request, %{text: text, kind: kind} = query)
       when is_binary(text) and kind in [nil, :decision] do
    hybrid(request, query)
  end

  defp run(request, _), do: words(request, nil)

  # A stand-alone operator command has no session to finish a cold build.
  # Let it catch up under a deadline. Interactive commands and tools only
  # read complete generations and never wait for a background build.
  defp hybrid(request, query) do
    timeout = if request.caller == :operator, do: 10_000, else: request.encoder.timeout_ms

    work = fn ->
      with {:ok, selection} <- select(request, query), do: fetch(request, selection)
    end

    case Index.bounded(work, timeout) do
      {:ok, _, _} = result -> result
      :words -> words(request, nil)
      {:error, reason} -> words(request, reason)
      _ -> words(request, :unavailable)
    end
  end

  @doc "Chooses a result or signals that word search is needed."
  @spec select(request :: map(), query :: map()) :: {:ok, map()} | {:error, term()} | :words
  def select(r, query) do
    with {:ok, rows, guard} <- pool(r, query) do
      {:ok, Map.merge(guard, Ranking.rank(rows, query.limit))}
    end
  end

  # One verified embedding for the entire project. Keep this boundary
  # available to the offline comparison so all policies see the same
  # authorized candidates and go through the same final verification.
  @doc "Collects candidate rows and their ranking evidence."
  @spec pool(request :: map(), query :: map()) ::
          {:ok, [map()], map()} | {:error, term()} | :words
  def pool(r, query) do
    with true <- not Capture.sensitive?(query.text) or {:error, :sensitive},
         :ok <- offered(r),
         {:ok, s} <- Snapshot.open(r.encoder),
         {:ok, eligible} <- eligible(r, s, query),
         true <- needs_vector?(eligible, s, query.text),
         {:ok, index} <- Index.load(s, r.caller == :operator),
         check = fn -> check(r, s, query, eligible) end,
         permit = fn -> confirm(check, eligible) end,
         rank = fn docs, vector, _digest ->
           named = Enum.map(docs.keys, &Ranking.key_document(&1, query))
           scored(named ++ docs.history, query, index, vector)
         end,
         {:ok, rows} <- Index.query(s, index, query.text, permit, rank) do
      allowed = MapSet.new(rows, & &1.pin)

      {:ok, rows,
       %{snapshot: s, space: index.space, allowed: allowed, limit: query.limit, check: check}}
    else
      false -> :words
      error -> error
    end
  end

  defp confirm(check, eligible) do
    with :ok <- check.(), do: {:ok, eligible}
  end

  # A passive probe can only read an already complete index. Decode the
  # numeric file alongside the in-memory journal cut. The linked reader
  # receives just a directory and dies with the bounded lookup on timeout.
  @doc "Probes the prepared data for an automatic memory query."
  @spec probe(request :: map(), query :: map()) :: term()
  def probe(%{caller: :passive} = r, %{text: text} = query) do
    # Prepared postings omit filtering by date, tags and task. They are
    # valid only for the CLI's unfiltered automatic decision query.
    with false <- Capture.sensitive?(text),
         {:ok, ^query} <- Query.new(%{text: text, kind: :decision}, [mode: :automatic], r.limit) do
      lookup(r, query)
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp lookup(%{read: {keys, catalog}} = r, query) do
    directory = r.encoder.policy.directory
    reader = Task.async(fn -> Vectors.read(directory) end)
    snapshot = Snapshot.from_read(r.encoder, keys, catalog, query)
    vectors = Task.await(reader, :infinity)

    with {:ok, s} <- snapshot,
         {:ok, index} <- vectors,
         true <- Index.complete?(s, index) or {:error, :indexing} do
      permit = fn -> permitted(r, s, query) end

      rank = fn docs, vector, digest ->
        documents = docs.keys ++ docs.history
        rows = scored(documents, query, index, vector)
        decision = Corroboration.decide(r, digest, query, rows, documents)
        selected(decision, s, index.space, docs)
      end

      Index.query(s, index, query.text, permit, rank)
    else
      bad when bad in [:missing, :invalid] -> {:error, :indexing}
      error -> error
    end
  end

  # Returning a closure over the catalog and ranked documents copies all
  # of them through both worker mailboxes. Return only the immutable
  # checks needed to repeat authorization against the caller's own cut.
  # Revision pins identify the full span. Alias visibility can change
  # independently of visibility of the underlying pin.
  defp selected({:select, pin}, s, space, docs) do
    proof = %{
      grant: s.grant,
      expires: s.expires,
      space: space,
      spans: Map.from_keys(Map.keys(s.docs), true),
      authorized: identities(docs)
    }

    {:verify, pin, proof}
  end

  defp selected(decision, _, _, _), do: decision

  defp identities(docs) do
    for row <- docs.keys ++ docs.history, do: {row.pin["span"] || Snapshot.id(row.pin), row.alias}
  end

  # The planner invokes this after its own pinned read. A change to a
  # competitor, visibility, model or grant during expansion also vetoes
  # delivery. Recompute all postings including previously denied results.
  @doc "Checks that the proof from a previous probe is still current."
  @spec verify_probe(request :: map(), query :: map(), proof :: map()) :: :ok | {:error, :stale}
  def verify_probe(%{read: {keys, {journal, manifest, catalog}}} = r, query, proof) do
    cut = %{
      encoder: r.encoder,
      grant: proof.grant,
      journal: journal,
      manifest: manifest,
      catalog: catalog,
      keys: keys,
      expires: proof.expires,
      docs: proof.spans,
      prepared: nil
    }

    with :ok <- Index.compatible(r.encoder, proof.space),
         {:ok, current} <- permitted(r, cut, query),
         true <- identities(current) == proof.authorized,
         :ok <- Snapshot.check(cut) do
      :ok
    else
      _ -> {:error, :stale}
    end
  end

  defp permitted(r, s, query) do
    with :ok <- offered(r),
         :ok <- r.permit.(),
         {:ok, rows} <- eligible(r, s, query),
         true <- rows.keys != [] or rows.history != [] do
      {:ok, rows}
    else
      false -> :words
      error -> error
    end
  end

  # A tool's read grant may exclude a key, a fork, this very conversation
  # or a source the caller cannot fetch. Only the enrolled host builds the
  # index. Project membership never substitutes for a tool's own authority.
  defp eligible(%{caller: :passive, named: named} = r, s, query) do
    with {:ok, rows} <- history_rows(r.history, s, query) do
      {:ok,
       %{
         keys: Enum.filter(named, &Map.has_key?(s.docs, &1.pin["span"])),
         history: Enum.filter(rows, &Map.has_key?(s.docs, Snapshot.id(&1.pin)))
       }}
    end
  end

  defp eligible(r, s, query) do
    with {:ok, keys} <- key_rows(r, s, query),
         {:ok, history} <- history_rows(r.history, s, query),
         do: {:ok, %{keys: keys, history: history}}
  end

  defp key_rows(%{memory: nil}, _, _), do: {:ok, []}

  # An episode filter has no equivalent on a named decision. A key cannot
  # satisfy such a constraint merely because the document is similar.
  defp key_rows(_, _, q)
       when q.id != nil or q.task != nil or q.tags != [] or q.related != [] or
              q.kind not in [nil, :decision],
       do: {:ok, []}

  defp key_rows(r, s, q) do
    with {:ok, rows} <- readable_keys(r, s) do
      {:ok,
       Enum.filter(rows, fn row ->
         row["session_id"] != q.exclude_origin and
           div(row["source_us"], 1_000_000) in q.from..q.to
       end)}
    end
  end

  defp readable_keys(%{memory: grant}, %{memory: grant, keys: keys}), do: {:ok, keys}

  defp readable_keys(%{memory: %{target: target, scope: scope} = grant}, %{
         memory: %{target: target, scope: scope}
       }),
       do: Memory.list(grant)

  defp readable_keys(_, _), do: {:error, :unauthorized}

  defp history_rows(nil, _, _), do: {:ok, []}

  defp history_rows(grant, s, query) do
    with {:ok, access} <- Episodes.embedding_access(grant),
         true <- access.binding == Episodes.binding_digest(s.grant) or {:error, :unauthorized} do
      if s.prepared,
        do: {:ok, Store.authorized(s.catalog, access, s.prepared)},
        else: {:ok, Store.ranking_rows(s.catalog, access, query)}
    end
  end

  # A late request hook may remove a tool after the session catalog is
  # assembled. Check the actual dispatch before forwarding model text.
  defp offered(%{caller: caller}) when caller in [:operator, :interactive], do: :ok
  defp offered(%{caller: :passive, authorize: check}), do: check.()
  defp offered(%{encoder: %{session: nil}}), do: :ok

  defp offered(r) do
    required = ~w(agent_memory episode_search episode_fetch)

    case Session.audited_input_entries(r.encoder.session, required) do
      [%{type: :user} | _] -> :ok
      _ -> {:error, :unauthorized}
    end
  end

  # Only the snapshot's own stock readers have no additional grant to
  # recheck. Tool grants can narrow either store, even for a combined query.
  defp check(
         %{memory: memory, history: grant, caller: caller},
         %{memory: memory, grant: grant},
         _,
         _
       )
       when caller in [:operator, :interactive], do: :ok

  defp check(r, s, query, previous) do
    if offered(r) == :ok and eligible(r, s, query) == {:ok, previous},
      do: :ok,
      else: {:error, :stale}
  end

  defp needs_vector?(eligible, s, text) do
    exact = String.downcase(String.trim(text))

    not Enum.any?(eligible.keys, &(&1["key"] == exact)) and
      (Enum.any?(eligible.keys, &Map.has_key?(s.docs, Snapshot.id(&1))) or
         Enum.any?(eligible.history, &Map.has_key?(s.docs, Snapshot.id(&1.pin))))
  end

  defp scored(documents, query, index, vector) do
    rows = for %{pin: pin} <- documents, do: index.rows[pin["span"] || Snapshot.id(pin)]
    Ranking.candidates(documents, query, Vectors.scores(rows, vector))
  end

  @doc "Fetches the selected content using the request's access policy."
  @spec fetch(request :: map(), selection :: map()) :: result()
  def fetch(r, selection) do
    with :ok <- validate(selection, r.limit),
         :ok <- Index.compatible(r.encoder, selection.space),
         :ok <- selection.check.(),
         :ok <- Snapshot.check(selection.snapshot),
         {:ok, rows} <- verify(r, selection.pins),
         :ok <- Snapshot.check(selection.snapshot) do
      {:ok, rows, nil}
    end
  end

  # A genuine citation can still be outside this task or time range.
  # Require the exact reference issued for this search before re-reading it.
  defp validate(%{pins: pins, allowed: allowed, limit: limit}, max)
       when length(pins) <= limit and length(pins) <= max do
    if Enum.uniq(pins) == pins and Enum.all?(pins, &MapSet.member?(allowed, &1)),
      do: :ok,
      else: {:error, :invalid_evidence}
  end

  defp validate(_, _), do: {:error, :invalid_evidence}

  # Start over against the live stores. Do not use a cached lexical list
  # or an operator grant on timeout, replacement, failed re-read or denial.
  defp words(r, reason) do
    with {:ok, keys} <- word_keys(r),
         {:ok, pins} <- word_history(r),
         {:ok, ordered} <- Semantic.merge(Enum.map(keys, &Ranking.key_ref/1), pins, r.limit),
         {:ok, rows} <- verify(r, ordered) do
      {:ok, Enum.uniq_by(rows, &Ranking.source/1), reason && safe_reason(reason)}
    end
  end

  defp word_keys(%{memory: nil}), do: {:ok, []}

  defp word_keys(r) do
    Memory.Search.explicit(r.memory, r.filters.text,
      timeout_ms: r.encoder.timeout_ms,
      limit: r.limit
    )
  end

  defp word_history(%{history: nil}), do: {:ok, []}
  defp word_history(r), do: Episodes.search(r.history, r.filters)

  defp verify(r, pins) when length(pins) <= r.limit do
    {history, keys} = Enum.split_with(pins, &(&1["kind"] == "episode"))

    with {:ok, episodes} <- expand(r.history, history),
         {:ok, decisions} <- recall(r.memory, keys),
         true <- ProjectMemory.current?(r.encoder.policy) or {:error, :unauthorized} do
      case r.caller do
        :keys -> {:ok, decisions}
        :history -> {:ok, Enum.map(episodes, &Evidence.ref/1)}
        _ -> ordered(pins, history, episodes, keys, decisions)
      end
    end
  end

  defp verify(_, _), do: {:error, :invalid_evidence}

  # Reassemble the two verified batches in rank order. Looking up the
  # display key would collapse distinct spans within a single episode.
  defp ordered(pins, history, episodes, keys, decisions) do
    quoted = Enum.map(episodes, &ProjectMemory.reference/1)
    saved = Enum.map(decisions, &Map.delete(&1, "scope"))
    results = Map.new(Enum.zip(history ++ keys, quoted ++ saved))
    {:ok, Enum.map(pins, &Map.fetch!(results, &1))}
  end

  defp expand(_, []), do: {:ok, []}
  defp expand(grant, pins), do: Episodes.fetch(grant, pins)

  defp recall(_, []), do: {:ok, []}

  defp recall(grant, pins) do
    with {:ok, rows} <- Memory.recall(grant, Enum.map(pins, & &1["key"])) do
      if Enum.map(rows, &Ranking.key_ref/1) == pins, do: {:ok, rows}, else: {:error, :stale}
    end
  end

  @doc "Reduces an internal search error to a displayable reason code."
  @spec safe_reason(reason :: term()) :: atom()
  def safe_reason(reason)
      when reason in [:timeout, :disabled, :stale, :sensitive, :indexing, :incompatible],
      do: reason

  def safe_reason(_), do: :unavailable
end
