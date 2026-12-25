defmodule Lemieux.CLI.ProjectMemory.Automatic do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory

  alias Lemieux.CLI.ProjectMemory.{
    Capture,
    Encoder,
    Index,
    Ranking,
    Search,
    Store,
    Support,
    Vectors
  }

  alias Lemieux.Memory
  alias Lemieux.Memory.{Episodes, Focus, Terms}
  alias Lemieux.Memory.Episodes.Query

  @switch ~r/\b(?:(?:new|other|another|different)\s+(?:task|topic)|(?:switch|move|jump|back)\s+to|(?:in|for)\s+(?:project|workspace|repo(?:sitory)?)\s+\S+)/iu
  @follow_up ~r/\A(?:ok(?:ay)?|yes|no|thanks?|go on|do it|try again|what else|and then|sounds good)[.!?]*\z/iu

  @doc "Checks whether a prompt is eligible for automatic recall."
  @spec eligible?(text :: String.t()) :: boolean()
  def eligible?(text) do
    not (Capture.sensitive?(text) or Capture.instruction?(text) or
           Regex.match?(@switch, text) or Regex.match?(@follow_up, String.trim(text)))
  end

  # Keep the session's priority, including its single-checkpoint resume
  # rule. A near match on a different attribute cannot authorize a quote
  # or a second search in another store.
  @doc "Checks whether a session row supports the requested fact."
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
  @doc "Reads current project decisions and returns a way to recheck access."
  @spec keys(policy :: map(), narrow :: function()) ::
          {:ok, list(), function()} | {:error, term()}
  def keys(policy, narrow) do
    memory = Memory.local({:project, policy.directory}, policy.scope, :read_only)

    with true <- ProjectMemory.current?(policy) or {:error, :unauthorized},
         grant = narrow.(memory),
         {:ok, keys} <- Memory.list(grant),
         true <- ProjectMemory.current?(policy) or {:error, :unauthorized} do
      {:ok, keys, fn -> Memory.authorize_list(grant, keys) end}
    end
  end

  # Neither the local service nor its derived files participate in a
  # trusted word decision. A cold index cannot erase a competing source.
  @doc "Selects an automatic suggestion within the supplied access scope."
  @spec select(encoder :: Encoder.t(), text :: String.t(), access :: map()) :: term()
  def select(encoder, text, access) do
    filters = %{text: text, kind: :decision}
    encoder = %{encoder | session: access.session}
    request = Map.merge(access, %{encoder: encoder, filters: filters, caller: :passive, limit: 8})

    with {:ok, query} <- Query.new(filters, [mode: :automatic], request.limit),
         {:ok, keys, permit} <- access.list_keys.() do
      decisions = Enum.filter(keys, &eligible_key?/1)
      literal = String.downcase(String.trim(text))

      case Enum.find(decisions, &(&1["key"] == literal)) do
        nil -> topic(Map.put(request, :permit, permit), query, decisions, keys)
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
          measure(Map.merge(r, %{read: {keys, catalog}, named: named}), query, reason)

        error ->
          error
      end
    end
  end

  # Check the aliases and both candidate sets again after the pinned read.
  # A second terminal can introduce a conflict without touching the winner.
  defp verifier(list, keys, check) do
    fn ->
      with {:ok, current, _} <- list.(),
           true <- current == keys or {:error, :stale},
           do: check.()
    end
  end

  # Only a turn without a supported decision spends time on a local
  # proposal. Include opening the full snapshot, metadata, embedding and
  # the final revision check in the cap. Never try to finish an index here.
  defp measure(r, query, reason) do
    # Both reads must use the same time base as the selector's turn deadline.
    # The bounded worker still enforces its own real timeout.
    monotonic_us = Map.get(r, :monotonic_us, fn -> System.monotonic_time(:microsecond) end)
    now = monotonic_us.()
    deadline = now + min(r.encoder.probe_timeout_ms * 1_000, div(r.deadline - now, 2))
    budget = div(deadline - now, 1_000)

    cond do
      not r.probe? or budget < 1 or length(query.words) < 2 ->
        {:abstain, reason, :skipped, nil}

      not File.regular?(Vectors.path(r.encoder.policy.directory)) ->
        {:abstain, reason, :indexing, nil}

      true ->
        # The worker timer starts after its input is copied. Reserve a
        # handoff margin and reject late arrivals against the original clock.
        result = Index.bounded(fn -> proposal(r, query) end, max(1, budget - 3))

        if monotonic_us.() <= deadline,
          do: finish(result, reason, r, query),
          else: report({:error, :timeout}, reason)
    end
  end

  defp proposal(r, query) do
    with {:ok, result} <- Search.probe(r, query), do: result
  end

  defp finish({:verify, pin, proof}, _, r, query),
    do: {:ok, pin, :corroborated, fn -> Search.verify_probe(r, query, proof) end}

  defp finish(result, reason, _, _), do: report(result, reason)

  defp report({:proposed, ref}, reason),
    do: {:abstain, if(reason == :miss, do: :review, else: reason), :proposed, ref}

  defp report(:miss, reason), do: {:abstain, reason, :miss, nil}
  defp report(:conflict, reason), do: {:abstain, reason, :conflict, nil}
  defp report(:words, reason), do: {:abstain, reason, :skipped, nil}

  defp report({:error, error}, _) when error in [:unauthorized, :capture_pending, :stale],
    do: {:error, error}

  defp report({:error, error}, reason), do: {:abstain, reason, Search.safe_reason(error), nil}
end
