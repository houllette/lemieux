defmodule RelationsMemory.Capture do
  @moduledoc """
  Projects approved entries from one durable transcript into an authorized graph.
  A caller persists the returned sequence only after success. A fork owns
  entries after its fork marker. Its copied prefix belongs to the original
  session, which can be caught up separately under its own capture policy.
  """
  alias Lemieux.{Contract, Entry, Store}
  alias Relations.{Decision, Evidence, Passage}
  alias RelationsMemory.Vectors

  @type decision :: %{
          required(:id) => String.t(),
          required(:subject) => String.t(),
          optional(:supersedes) => String.t()
        }
  @type policy :: (String.t(), Entry.t() -> :skip | {:keep, String.t(), decision() | nil})

  @doc "Atomically writes each approved excerpt and decision, returning the last examined sequence."
  @spec catch_up(
          store :: Store.t(),
          session_id :: String.t(),
          graph :: Relations.db(),
          cursor :: integer(),
          policy :: policy()
        ) ::
          {:ok, integer()} | {:error, term()}
  def catch_up(store, session_id, graph, cursor, policy),
    do: catch_up(store, session_id, graph, cursor, policy, fn _ -> :ok end)

  @doc "Acknowledges each eligible entry after its capture policy and graph write succeed."
  @spec catch_up(
          store :: Store.t(),
          session_id :: String.t(),
          graph :: Relations.db(),
          cursor :: integer(),
          policy :: policy(),
          ack :: (integer() -> :ok | {:error, term()})
        ) :: {:ok, integer()} | {:error, term()}
  def catch_up(store, session_id, graph, cursor, policy, ack),
    do: catch_up(store, session_id, graph, cursor, policy, ack, nil)

  @doc "Project approved text into a model-bound graph. Encode before acquiring the write transaction."
  @spec catch_up(
          store :: Store.t(),
          session_id :: String.t(),
          graph :: Relations.db(),
          cursor :: integer(),
          policy :: policy(),
          ack :: (integer() -> :ok | {:error, term()}),
          embedder :: Lemieux.Embeddings.t() | nil
        ) ::
          {:ok, integer()} | {:error, term()}
  def catch_up(store, session_id, graph, cursor, policy, ack, embedder) do
    with :ok <- Vectors.check(graph, embedder), {:ok, entries} <- Store.read(store, session_id) do
      fork = Enum.find(Enum.reverse(entries), &(&1.type == :fork))
      after_seq = if fork, do: max(cursor, fork.seq), else: cursor

      entries
      |> Enum.drop_while(&(&1.seq <= after_seq))
      |> Enum.reduce_while({:ok, after_seq}, fn entry, _acc ->
        result =
          if eligible?(entry) do
            with :ok <- capture(entry, session_id, graph, policy, fork, embedder),
                 do: ack.(entry.seq)
          else
            :ok
          end

        case result do
          :ok -> {:cont, {:ok, entry.seq}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp capture(entry, session, graph, policy, fork, embedder) do
    case policy.(session, entry) do
      {:keep, text, decision} when is_binary(text) ->
        revision = Contract.sha256(Entry.encode!(entry))
        ref = {session, revision, entry.id}

        with {:ok, vector} <- Vectors.encode(embedder, :document, text) do
          case Relatex.transaction(graph, fn tx ->
                 with :ok <- Vectors.check(tx, embedder),
                      {:ok, content} <- content(tx, entry, session, text, fork),
                      {:ok, _} <- Passage.put(tx, ref, content, vector: vector),
                      :ok <- record_decision(tx, ref, text, decision) do
                   :ok
                 else
                   {:error, reason} -> Relatex.rollback(tx, reason)
                 end
               end) do
            {:ok, :ok, _bookmark} -> :ok
            {:error, _} = error -> error
          end
        end

      :skip ->
        :ok

      _other ->
        {:error, :invalid_capture}
    end
  end

  @doc false
  @spec eligible?(entry :: Entry.t()) :: boolean()
  def eligible?(%Entry{meta: %{"synthetic" => value}}) when value not in [nil, false], do: false
  def eligible?(%Entry{meta: %{"authored_ranges" => []}}), do: false
  def eligible?(%Entry{type: :tool_result, payload: %{"name" => "agent_memory"}}), do: false

  def eligible?(%Entry{
        type: :tool_result,
        payload: %{"metadata" => %{"evidence_origin" => "derived"}}
      }),
      do: false

  def eligible?(%Entry{type: :user, payload: payload}),
    do: is_binary(payload["text"]) && !payload["stop_hook"] && is_nil(payload["source"])

  def eligible?(%Entry{type: :tool_result, payload: %{"output" => text}}), do: is_binary(text)
  def eligible?(_entry), do: false

  defp content(_tx, %Entry{type: :user} = entry, session, text, fork) do
    lineage = lineage(entry, fork) |> URI.encode_query()

    {:ok,
     {:uri, "lemieux:#{URI.encode_www_form(session)}/#{URI.encode_www_form(entry.id)}?#{lineage}",
      text}}
  end

  defp content(tx, entry, session, text, fork) do
    call = %Evidence{
      session_id: session,
      call_id: entry.payload["call_id"],
      tool: entry.payload["name"],
      output: text,
      status: if(entry.payload["error"], do: :error, else: :ok),
      metadata: Map.put(lineage(entry, fork), "entry_id", entry.id)
    }

    with {:ok, _} <- Evidence.record(tx, call), do: {:ok, {:evidence, session, call.call_id}}
  end

  defp lineage(entry, nil), do: %{"parent_entry" => entry.parent_id || ""}

  defp lineage(entry, fork),
    do:
      Map.merge(lineage(entry, nil), %{
        "fork_from" => fork.payload["from"],
        "fork_at" => fork.parent_id || ""
      })

  defp record_decision(_tx, _ref, _text, nil), do: :ok

  defp record_decision(tx, ref, text, %{id: id, subject: subject} = claim) do
    decision = %Decision{
      id: id,
      subject: subject,
      text: text,
      sources: [ref],
      supersedes: Map.get(claim, :supersedes)
    }

    with {:ok, _} <- Decision.record(tx, decision), do: :ok
  end

  defp record_decision(_tx, _ref, _text, _invalid), do: {:error, :invalid_decision}
end
