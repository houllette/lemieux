defmodule Lemieux.Extensions.AgentMemory.Storage do
  @moduledoc """
  Stores the bundled agent memory tool's selected source spans.

  Session records live in a compare-and-swap transcript document whose namespace
  includes the originating session ID. Resume restores it, while a fork opens
  its own namespace. Project records use a host-selected private directory
  on a POSIX filesystem. Native Windows supports session memory.
  The caller resolves the committed source in the originating session before
  calling `put/6`. This layer checks its role, citation and verbatim excerpt.

  A key has one current source. Changing it requires the current entry ID.
  Withdrawing a record erases its indexed excerpt. A bounded list of retired
  source fingerprints prevents a late retry from recreating a withdrawn
  revision. A session holds 32 keys and a project holds 128, including
  withdrawn keys. Each key permits up to 64 source revisions. Transcripts
  and already dispatched requests retain their own historical content.
  """

  alias Lemieux.{Contract, Entry, Session}
  alias Lemieux.Extensions.AgentMemory.Storage.Project
  alias Lemieux.Extensions.SourceMemory.Index

  @type target :: {:session, Session.session()} | {:project, Path.t()}
  @type row :: %{String.t() => term()}
  @max_session_keys 32
  @max_revisions 64
  @key ~r/\A[a-z0-9][a-z0-9._-]{0,63}\z/

  @doc "Records an approved original span, optionally replacing a specific current source."
  @spec put(
          target :: target(),
          origin :: String.t(),
          entry :: Entry.t(),
          key :: String.t(),
          excerpt :: String.t(),
          previous :: String.t() | nil
        ) ::
          {:ok, row()} | {:error, term()}
  def put(target, origin, entry, key, excerpt, previous \\ nil) do
    with :ok <- valid_key(key),
         {:ok, row} <- row(target, origin, entry, key, excerpt) do
      update(target, key, true, &record(&1, row, previous))
    end
  end

  @doc "Reads the current source for one exact key."
  @spec recall(target :: target(), key :: String.t()) :: {:ok, row()} | {:error, term()}
  def recall(target, key) do
    with {:ok, [row]} <- lookup(target, [key]), do: {:ok, row}
  end

  @doc "Reads one complete set of up to eight requested keys, in caller order."
  @spec lookup(target :: target(), keys :: [String.t()]) :: {:ok, [row()]} | {:error, term()}
  def lookup(target, keys) when is_list(keys) and length(keys) in 1..8 do
    with true <- Enum.all?(keys, &valid_key?/1) and Enum.uniq(keys) == keys,
         {:ok, slots} <- read_many(target, keys) do
      rows = for %{"active" => row} <- slots, is_map(row), do: row
      if length(rows) == length(keys), do: {:ok, rows}, else: {:error, :not_found}
    else
      false -> {:error, :invalid_key}
      {:error, :enoent} -> {:error, :not_found}
      error -> error
    end
  end

  def lookup(_target, _keys), do: {:error, :invalid_key}

  @doc "Whether a key can be recorded or requested by the agent memory tool."
  @spec valid_key?(key :: term()) :: boolean()
  def valid_key?(key), do: valid_key(key) == :ok

  @doc "Returns the current records in key order. The tool controls its display budget."
  @spec list(target :: target()) :: {:ok, [row()]} | {:error, term()}
  def list(target) do
    with {:ok, slots} <- slots(target) do
      rows = for %{"active" => row} <- slots, is_map(row), do: row
      {:ok, Enum.sort_by(rows, & &1["key"])}
    end
  end

  @doc "Withdraws the specified current source. Identical withdrawal is idempotent."
  @spec forget(target :: target(), key :: String.t(), expected :: String.t()) ::
          :ok | {:error, term()}
  def forget(target, key, expected) do
    with :ok <- valid_key(key),
         true <- id?(expected) do
      update(target, key, false, &withdraw(&1, expected))
    else
      false -> {:error, :invalid_source}
      error -> error
    end
  end

  defp valid_key(key) when is_binary(key) and byte_size(key) in 1..64 do
    if Regex.match?(@key, key), do: :ok, else: {:error, :invalid_key}
  end

  defp valid_key(_), do: {:error, :invalid_key}
  defp id?(id), do: is_binary(id) and byte_size(id) in 1..256 and String.valid?(id)

  defp row(target, origin, %Entry{} = entry, key, excerpt) do
    with true <- id?(origin) and id?(entry.id) and Index.eligible?(entry),
         {:ok, scope} <- scope(target, origin),
         {text, type_fields} <- fields(target, entry, origin),
         true <- valid_excerpt?(text, excerpt) do
      {:ok,
       Map.merge(type_fields, %{
         "key" => key,
         "scope" => scope,
         "session_id" => origin,
         "entry_id" => entry.id,
         "revision" => Contract.sha256(Entry.encode!(entry)),
         "excerpt" => excerpt
       })}
    else
      _invalid -> {:error, :invalid_source}
    end
  end

  defp valid_excerpt?(text, excerpt) when is_binary(excerpt) and byte_size(excerpt) in 1..512,
    do:
      is_binary(text) and String.valid?(excerpt) and String.trim(excerpt) != "" and
        String.contains?(text, excerpt)

  defp valid_excerpt?(_text, _excerpt), do: false

  defp scope({:session, session}, id) do
    if Session.id(session) == id, do: {:ok, id}, else: :error
  end

  defp scope({:project, path}, _) when is_binary(path) and path != "", do: {:ok, "project"}
  defp scope(_target, _id), do: :error

  defp fields(_target, %Entry{type: :user, payload: payload}, _id),
    do: {payload["text"], %{"kind" => "decision"}}

  defp fields({:session, _}, %Entry{type: :tool_result, payload: %{"name" => "read"} = p}, id),
    do:
      {p["output"],
       %{"kind" => "observation", "tool" => "read", "workspace_revision" => "session:" <> id}}

  defp fields(_target, _entry, _id), do: :error

  defp record(%{"active" => row} = slot, row, _previous), do: {:ok, slot, {:ok, row}}

  defp record(slot, row, previous) do
    retired = if slot, do: slot["retired"], else: []
    current = slot && get_in(slot, ["active", "entry_id"])

    cond do
      Contract.sha256(row["entry_id"]) in retired -> {:error, :withdrawn}
      previous != current or row["entry_id"] == current -> {:error, :conflict}
      length(retired) + if(current, do: 1, else: 0) >= @max_revisions -> {:error, :capacity}
      true -> {:ok, %{"active" => row, "retired" => retire(retired, current)}, {:ok, row}}
    end
  end

  defp withdraw(%{"active" => %{"entry_id" => id}, "retired" => retired}, id),
    do: {:ok, %{"active" => nil, "retired" => retire(retired, id)}, :ok}

  defp withdraw(%{"active" => nil, "retired" => [last | _]} = slot, expected) do
    if last == Contract.sha256(expected), do: {:ok, slot, :ok}, else: {:error, :not_found}
  end

  defp withdraw(nil, _expected), do: {:error, :not_found}
  defp withdraw(_slot, _expected), do: {:error, :conflict}
  defp retire(retired, nil), do: retired
  defp retire(retired, id), do: [Contract.sha256(id) | retired]

  defp read_many({:session, session}, keys) do
    with {:ok, _, _, slots} <- document(session), do: {:ok, Enum.map(keys, &Map.get(slots, &1))}
  end

  defp read_many({:project, path}, [key]) do
    with {:ok, slot} <- Project.read(path, key), do: {:ok, [slot]}
  end

  defp read_many({:project, path}, keys), do: Project.read_many(path, keys)

  defp slots({:session, session}) do
    with {:ok, _, _, slots} <- document(session), do: {:ok, Map.values(slots)}
  end

  defp slots({:project, path}), do: Project.list(path)

  defp update({:session, session}, key, _create?, change),
    do: update_session(session, key, change, 5)

  defp update({:project, path}, key, create?, change),
    do: Project.update(path, key, create?, change)

  defp update_session(_session, _key, _change, 0), do: {:error, :busy}

  defp update_session(session, key, change, attempts) do
    with {:ok, namespace, rev, slots} <- document(session),
         before = Map.get(slots, key),
         {:ok, after_slot, reply} <- change.(before),
         :ok <- room(slots, key),
         :ok <- commit(session, namespace, rev, slots, key, before, after_slot) do
      reply
    else
      {:error, {:conflict, _version}} -> update_session(session, key, change, attempts - 1)
      {:error, :document_too_large} -> {:error, :capacity}
      error -> error
    end
  end

  defp room(slots, key) when is_map_key(slots, key) or map_size(slots) < @max_session_keys,
    do: :ok

  defp room(_slots, _key), do: {:error, :capacity}

  defp commit(_session, _namespace, _rev, _slots, _key, same, same), do: :ok

  defp commit(session, namespace, rev, slots, key, _before, after_slot) do
    data = %{"version" => 1, "slots" => Map.put(slots, key, after_slot)}
    with {:ok, _doc} <- Session.put_document(session, namespace, rev, data), do: :ok
  end

  defp document(session) do
    # Extension documents normally follow a fork's copied prefix. A new
    # namespace ensures that a fork cannot see or mutate its parent's notes.
    namespace = "agent_memory/" <> Contract.sha256(Session.id(session))

    case Session.document(session, namespace) do
      {:ok, %{revision: 0, value: nil}} ->
        {:ok, namespace, 0, %{}}

      {:ok, %{revision: n, value: %{"version" => 1, "slots" => slots}}} when is_map(slots) ->
        {:ok, namespace, n, slots}

      _invalid ->
        {:error, :invalid_document}
    end
  end
end
