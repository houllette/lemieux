defmodule Lemieux.CLI.ProjectMemory.Search do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Capture, Encoder, Index, Snapshot, Store, Vectors}
  alias Lemieux.Memory
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.{Catalog, Evidence, Query, Semantic}
  alias Lemieux.Session

  @type result :: {:ok, [map()], atom() | nil} | {:error, term()}

  @spec project(encoder :: Encoder.t(), query :: String.t(), caller :: :operator | :interactive) ::
          result()
  def project(encoder, query, caller) do
    with {:ok, request} <- request(encoder, query, caller), do: run(request)
  end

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

  @spec keys(encoder :: Encoder.t(), memory :: Memory.t(), query :: String.t()) :: result()
  def keys(encoder, memory, query) do
    run(%{
      encoder: encoder,
      caller: :keys,
      memory: memory,
      history: nil,
      filters: %{text: query},
      limit: 3
    })
  end

  @spec history(encoder :: Encoder.t(), grant :: Episodes.t(), filters :: map()) :: result()
  def history(encoder, grant, filters) do
    run(%{
      encoder: encoder,
      caller: :history,
      memory: nil,
      history: grant,
      filters: filters,
      limit: grant.max_results
    })
  end

  defp run(request) do
    with {:ok, query} <- Query.new(request.filters, [], request.limit), do: run(request, query)
  end

  defp run(request, %{text: text, kind: kind} = query)
       when is_binary(text) and kind in [nil, :decision] do
    if Capture.sensitive?(text), do: words(request, :sensitive), else: hybrid(request, query)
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

  @spec select(request :: map(), query :: map()) :: {:ok, map()} | {:error, term()} | :words
  def select(r, query) do
    with :ok <- offered(r),
         {:ok, s} <- Snapshot.open(r.encoder),
         {:ok, eligible} <- eligible(r, s, query),
         true <- needs_vector?(eligible, s, query.text),
         {:ok, index} <- Index.load(s, r.caller == :operator),
         check = fn -> check(r, s, query, eligible) end,
         {:ok, vector} <- Index.query(s, index, query.text, check),
         :ok <- check.(),
         scores = fn row -> similarity(row, index, vector) end,
         {:ok, keys} <- rank_keys(eligible.keys, query, scores),
         {:ok, pins} <- rank_history(eligible, query, scores) do
      {:ok, %{keys: keys, pins: pins, snapshot: s, space: index.space}}
    else
      false -> :words
      error -> error
    end
  end

  # A tool's read grant may exclude a key, a fork, this very conversation
  # or a source the caller cannot fetch. Only the enrolled host builds the
  # index. Project membership never substitutes for a tool's own authority.
  defp eligible(r, s, query) do
    with {:ok, keys} <- key_rows(r, s),
         {:ok, words, pins} <- history_rows(r.history, s, query) do
      {:ok, %{keys: keys, words: words, pins: pins}}
    end
  end

  defp key_rows(%{memory: nil}, _), do: {:ok, []}
  defp key_rows(%{caller: :keys, memory: grant}, _), do: Memory.list(grant)
  defp key_rows(_, s), do: {:ok, s.keys}

  defp history_rows(nil, _, _), do: {:ok, [], []}

  defp history_rows(grant, s, query) do
    filter = %{query | words: [], text: nil, kind: :decision, limit: 512}

    with {:ok, access} <- Episodes.embedding_access(grant),
         true <- access.binding == Episodes.binding_digest(s.grant) or {:error, :unauthorized},
         {:ok, words} <- Store.search_catalog(s.catalog, access, query),
         candidates = Catalog.candidates(s.catalog, access.binding, filter),
         {:ok, pins} <- Query.resolve(candidates, filter, access.permit) do
      {:ok, words, pins}
    end
  end

  # A late request hook may remove a tool after the session catalog is
  # assembled. Check the actual dispatch before forwarding model text.
  defp offered(%{caller: caller}) when caller in [:operator, :interactive], do: :ok
  defp offered(%{encoder: %{session: nil}}), do: :ok

  defp offered(r) do
    required = ~w(agent_memory episode_search episode_fetch)

    case Session.audited_input_entries(r.encoder.session, required) do
      [%{type: :user} | _] -> :ok
      _ -> {:error, :unauthorized}
    end
  end

  defp check(%{caller: caller}, _, _, _) when caller in [:operator, :interactive], do: :ok

  defp check(r, s, query, previous) do
    if offered(r) == :ok and eligible(r, s, query) == {:ok, previous},
      do: :ok,
      else: {:error, :stale}
  end

  defp needs_vector?(eligible, s, text) do
    exact = String.downcase(String.trim(text))

    not Enum.any?(eligible.keys, &(&1["key"] == exact)) and
      Enum.any?(eligible.keys ++ eligible.pins, &Map.has_key?(s.docs, Snapshot.id(&1)))
  end

  defp similarity(row, index, vector) do
    case Map.fetch(index.rows, Snapshot.id(row)) do
      {:ok, packed} -> Vectors.similarity(vector, packed)
      :error -> 0.0
    end
  end

  defp rank_keys(keys, query, scores) do
    Memory.Search.ranked(keys, query.text, Enum.map(keys, scores), query.limit)
  end

  defp rank_history(eligible, query, scores) do
    ranked =
      eligible.pins
      |> Enum.map(&{scores.(&1), &1})
      |> Enum.filter(&(elem(&1, 0) >= 0.30))
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> Enum.map(&elem(&1, 1))

    Semantic.merge(eligible.words, ranked, query.limit)
  end

  @spec fetch(request :: map(), selection :: map()) :: result()
  def fetch(r, selection) do
    with :ok <- Index.compatible(r.encoder, selection.space),
         :ok <- Snapshot.check(selection.snapshot),
         {:ok, rows} <- verify(r, selection.keys, selection.pins),
         :ok <- Snapshot.check(selection.snapshot) do
      {:ok, rows, nil}
    end
  end

  # Start over against the live stores. Do not use a cached lexical list
  # or an operator grant on timeout, replacement, failed re-read or denial.
  defp words(r, reason) do
    with {:ok, keys} <- word_keys(r),
         {:ok, pins} <- word_history(r),
         {:ok, rows} <- verify(r, keys, pins) do
      {:ok, rows, reason && safe_reason(reason)}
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

  defp verify(r, keys, pins) do
    with {:ok, history} <- expand(r.history, pins),
         :ok <- verify_keys(r.memory, keys),
         true <- ProjectMemory.current?(r.encoder.policy) or {:error, :unauthorized} do
      case r.caller do
        :keys ->
          {:ok, keys}

        :history ->
          {:ok, Enum.map(history, &Evidence.ref/1)}

        _ ->
          keys = Enum.map(keys, &Map.delete(&1, "scope"))
          Semantic.merge(keys, Enum.map(history, &ProjectMemory.reference/1), r.limit)
      end
    end
  end

  defp expand(_, []), do: {:ok, []}
  defp expand(grant, pins), do: Episodes.fetch(grant, pins)

  defp verify_keys(_, []), do: :ok

  defp verify_keys(grant, keys) do
    case Memory.recall(grant, Enum.map(keys, & &1["key"])) do
      {:ok, ^keys} -> :ok
      _ -> {:error, :stale}
    end
  end

  defp safe_reason(reason)
       when reason in [:timeout, :disabled, :stale, :sensitive, :indexing, :incompatible],
       do: reason

  defp safe_reason(_), do: :unavailable
end
