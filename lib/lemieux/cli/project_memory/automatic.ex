defmodule Lemieux.CLI.ProjectMemory.Automatic do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory

  alias Lemieux.CLI.ProjectMemory.{
    Capture,
    Encoder,
    Index,
    Ranking,
    Search,
    Snapshot,
    Store,
    Support,
    Vectors
  }

  alias Lemieux.{Contract, Memory}
  alias Lemieux.Memory.{Episodes, Focus, Terms}
  alias Lemieux.Memory.Episodes.Query

  @measurement_ms 100
  @switch ~r/\b(?:(?:new|other|another|different)\s+(?:task|topic)|(?:switch|move|jump|back)\s+to|(?:in|for)\s+(?:project|workspace|repo(?:sitory)?)\s+\S+)/iu
  @follow_up ~r/\A(?:ok(?:ay)?|yes|no|thanks?|go on|do it|try again|what else|and then|sounds good)[.!?]*\z/iu

  @spec eligible?(text :: String.t()) :: boolean()
  def eligible?(text) do
    not (Capture.sensitive?(text) or Capture.instruction?(text) or
           Regex.match?(@switch, text) or Regex.match?(@follow_up, String.trim(text)))
  end

  # Keep the session's priority, including its single-checkpoint resume
  # rule. A near match on a different attribute cannot authorize a quote
  # or a second search in another store.
  @spec session_supported?(row :: map(), text :: String.t()) :: boolean()
  def session_supported?(row, text) do
    query = %{text: text, words: Terms.query(text)}

    eligible_key?(row) and
      (Focus.continuation?(text) or
         match?(
           {:ok, _, _},
           Support.choose([Ranking.key_document(row, query)], query, MapSet.new())
         ))
  end

  # The workspace grant covers the entire batch. Check its epoch at
  # both ends, keeping all tool list and per-key recall hooks in between.
  # Reopening the same consent file 128 times per pass can exhaust the
  # turn budget before checking for conflicts. The final pinned read
  # always uses the original grant.
  @spec keys(policy :: map(), narrow :: function()) :: {:ok, list()} | {:error, term()}
  def keys(policy, narrow) do
    memory = Memory.local({:project, policy.directory}, policy.scope, :read_only)

    with true <- ProjectMemory.current?(policy) or {:error, :unauthorized},
         {:ok, _} = result <- Memory.list(narrow.(memory)),
         true <- ProjectMemory.current?(policy) or {:error, :unauthorized},
         do: result
  end

  # Neither the local service nor its derived files participate in a
  # trusted word decision. A cold index cannot erase a competing source.
  @spec select(encoder :: Encoder.t(), text :: String.t(), access :: map()) :: term()
  def select(encoder, text, access) do
    filters = %{text: text, kind: :decision}
    encoder = %{encoder | session: access.session}
    request = Map.merge(access, %{encoder: encoder, filters: filters, caller: :passive, limit: 8})

    with {:ok, query} <- Query.new(filters, [mode: :automatic], request.limit),
         {:ok, keys} <- access.list_keys.() do
      decisions = Enum.filter(keys, &eligible_key?/1)
      literal = String.downcase(String.trim(text))

      case Enum.find(decisions, &(&1["key"] == literal)) do
        nil -> topic(request, query, decisions, keys)
        row -> {:ok, Ranking.key_ref(row), :exact, &exact/0}
      end
    end
  end

  # The planner re-authorizes and reads the exact key by revision.
  # A literal name needs no additional check for competing topic hits.
  defp exact, do: :ok

  defp eligible_key?(%{"kind" => "decision"} = row),
    do: not Capture.sensitive?(row["key"] <> " " <> row["excerpt"])

  defp eligible_key?(_), do: false

  defp topic(r, query, decisions, keys) do
    named = Enum.map(decisions, &Ranking.key_document(&1, query))

    with {:ok, access} <- Episodes.embedding_access(r.history),
         {:ok, rows, check, catalog} <- Store.word_rows(r.encoder.policy, access, query) do
      history = Enum.reject(rows, &Capture.sensitive?(&1.text))

      case Support.choose(named ++ history, query, r.visible) do
        {:ok, pin, support} ->
          {:ok, pin, support, verifier(r.list_keys, keys, check)}

        {:abstain, reason} ->
          measure(Map.put(r, :read, {keys, catalog}), query, reason)

        error ->
          error
      end
    end
  end

  # Check the aliases and both candidate sets again after the pinned read.
  # A second terminal can introduce a conflict without touching the winner.
  defp verifier(list, keys, check) do
    fn ->
      with {:ok, current} <- list.(),
           true <- current == keys or {:error, :stale},
           do: check.()
    end
  end

  # Only a turn without a supported decision spends time on a local
  # proposal. Include opening the full snapshot, metadata, embedding and
  # the final revision check in the cap. Never try to finish an index here.
  defp measure(r, query, reason) do
    now = System.monotonic_time(:microsecond)
    deadline = min(now + @measurement_ms * 1_000, now + div(r.deadline - now, 2))
    budget = div(deadline - now, 1_000)

    cond do
      r.retry || budget < 1 || length(query.words) < 2 ->
        {:abstain, reason, :skipped, nil}

      not File.regular?(Vectors.path(r.encoder.policy.directory)) ->
        {:abstain, reason, :indexing, nil}

      true ->
        # The worker timer starts after its input is copied. Reserve a
        # handoff margin and reject late arrivals against the original clock.
        result = Index.bounded(fn -> proposal(r, query) end, max(1, budget - 3))

        if System.monotonic_time(:microsecond) <= deadline,
          do: report(result, reason),
          else: report({:error, :timeout}, reason)
    end
  end

  # The pool checked both grants and candidate sets after the encoder
  # returned. Recheck the generation after ranking. Only a fingerprint
  # leaves this worker, so there is no need to expand any quotations.
  # A delivery always goes through the planner's separate pinned read.
  defp proposal(r, query) do
    with {:ok, rows, guard} <- Search.pool(r, query),
         %{outcome: :ranked, pins: [pin | _]} <- Ranking.rank(rows, query.limit),
         true <- Enum.any?(rows, &(&1.pin == pin and Ranking.vector_match?(&1))),
         :ok <- Snapshot.check(guard.snapshot) do
      ref = [pin["entry_id"], pin["source_revision"] || pin["revision"]]
      {:proposed, Contract.sha256(JSON.encode!(ref))}
    end
  end

  defp report({:proposed, ref}, reason),
    do: {:abstain, if(reason == :miss, do: :review, else: reason), :proposed, ref}

  defp report(false, reason), do: {:abstain, reason, :miss, nil}
  defp report(%{outcome: result}, reason), do: {:abstain, reason, result, nil}
  defp report(:words, reason), do: {:abstain, reason, :skipped, nil}

  defp report({:error, error}, _) when error in [:unauthorized, :capture_pending, :stale],
    do: {:error, error}

  defp report({:error, error}, reason), do: {:abstain, reason, Search.safe_reason(error), nil}
end
