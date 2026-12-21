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
  alias Lemieux.Memory.Backend

  @type target ::
          {:session, Session.session()}
          | {:project, Path.t()}
          | {:backend, Backend.t(), String.t()}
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
          previous :: String.t() | nil,
          ttl_seconds :: pos_integer() | nil
        ) ::
          {:ok, row()} | {:error, term()}
  def put(target, origin, entry, key, excerpt, previous \\ nil, ttl_seconds \\ nil) do
    with {:ok, row} <- prepare(target, origin, entry, key, excerpt, ttl_seconds) do
      update(target, key, true, &record(&1, row, previous, &2))
    end
  end

  defp prepare(target, origin, entry, key, excerpt, ttl) do
    with :ok <- valid_key(key),
         {:ok, row} <- row(target, origin, entry, key, excerpt),
         do: expire(row, ttl)
  end

  @doc "Creates an explicit operator decision with a fresh citation. Corrections require the current ID."
  @spec set(
          target :: target(),
          key :: String.t(),
          text :: String.t(),
          previous :: String.t() | nil,
          ttl :: pos_integer() | nil
        ) ::
          {:ok, row()} | {:error, term()}
  def set(target, key, text, previous \\ nil, ttl \\ nil) do
    origin =
      case target do
        {:session, session} -> Session.id(session)
        {:project, _} -> "operator"
        {:backend, _, _} -> "operator"
      end

    entry = Entry.new(:user, %{"text" => text}, meta: %{"origin" => "operator"})
    put(target, origin, entry, key, text, previous, ttl)
  end

  # When a project grant can be revoked independently of a key, the
  # local grant check and the entry-ID check belong under the same lock.
  # This check must only read local metadata and never call a service.
  @doc false
  @spec edit_project(
          directory :: Path.t(),
          key :: String.t(),
          change :: tuple(),
          current? :: (-> boolean())
        ) ::
          {:ok, map()} | {:error, term()}
  def edit_project(dir, key, {:set, text, previous, ttl}, current?) do
    entry = Entry.new(:user, %{"text" => text}, meta: %{"origin" => "operator"})

    with {:ok, row} <- prepare({:project, dir}, "operator", entry, key, text, ttl),
         {:ok, result} <-
           Project.update(dir, key, true, checked(current?, &record(&1, row, previous, &2))) do
      {:ok, Map.delete(result, "excerpt")}
    end
  end

  def edit_project(dir, key, {:forget, id}, current?) do
    change = checked(current?, fn slot, _ -> withdraw(slot, id) end)

    with :ok <- valid_key(key),
         true <- id?(id) or {:error, :invalid_source},
         :ok <- Project.update(dir, key, false, change),
         do: {:ok, %{"forgotten" => key}}
  end

  defp checked(current?, change) do
    fn slot, floor ->
      if current?.(), do: change.(slot, floor), else: {:error, :unauthorized}
    end
  end

  defp expire(row, nil), do: {:ok, row}

  defp expire(row, ttl) when ttl in 1..315_360_000 do
    expires = div(row["source_us"], 1_000_000) + ttl

    if expires > System.os_time(:second),
      do: {:ok, Map.put(row, "expires_at", expires)},
      else: {:error, :expired}
  end

  defp expire(_, _), do: {:error, :invalid_ttl}

  defp live?(nil, _now), do: false
  defp live?(row, now), do: is_nil(row["expires_at"]) or row["expires_at"] > now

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
      now = System.os_time(:second)
      rows = for %{"active" => row} <- slots, live?(row, now), do: row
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
    with {:ok, slots} <- slots(target), do: {:ok, active(slots)}
  end

  @doc false
  @spec active(slots :: [map()]) :: [row()]
  def active(slots) do
    now = System.os_time(:second)
    rows = for %{"active" => row} <- slots, live?(row, now), do: row
    Enum.sort_by(rows, & &1["key"])
  end

  @doc "Reports key capacity and retired revisions without disclosing excerpts."
  @spec status(target :: target()) :: {:ok, map()} | {:error, term()}
  def status(target) do
    with {:ok, slots} <- slots(target) do
      now = System.os_time(:second)
      limit = if elem(target, 0) == :session, do: @max_session_keys, else: Project.limit()
      active = Enum.count(slots, &live?(&1["active"], now))
      withdrawn = Enum.count(slots, &is_nil(&1["active"]))

      {:ok,
       %{
         "active" => active,
         "withdrawn" => withdrawn,
         "expired" => length(slots) - active - withdrawn,
         "capacity" => limit,
         "available" => limit - length(slots),
         "max_revisions" => @max_revisions,
         "retired_revisions" => Enum.sum(Enum.map(slots, &length(&1["retired"])))
       }}
    end
  end

  @doc """
  Reclaims expired and withdrawn slots and clears retired revisions. A durable
  cutoff rejects new admissions of sources dated at or before this operation,
  including queued deliveries. Existing active records remain readable.
  """
  @spec prune(target :: target()) :: :ok | {:error, term()}
  def prune({:project, dir}), do: Project.prune(dir, &compact/2)

  def prune({:backend, _, _} = target) do
    Backend.run(target, fn doc ->
      cutoff = max(doc["floor"], System.os_time(:microsecond))

      kept =
        for {key, slot} <- doc["slots"], row = compact(slot, cutoff), into: %{}, do: {key, row}

      {:ok, %{doc | "slots" => kept, "floor" => cutoff}, :ok}
    end)
  end

  def prune({:session, session}) do
    with {:ok, namespace, rev, slots, floor} <- document(session) do
      cutoff = max(floor, System.os_time(:microsecond))

      kept =
        for {key, slot} <- slots,
            after_slot = compact(slot, cutoff),
            into: %{},
            do: {key, after_slot}

      save(session, namespace, rev, kept, cutoff)
    end
  end

  defp compact(slot, cutoff) do
    if live?(slot["active"], div(cutoff, 1_000_000)), do: %{slot | "retired" => []}
  end

  @doc "Withdraws the specified current source. Identical withdrawal is idempotent."
  @spec forget(target :: target(), key :: String.t(), expected :: String.t()) ::
          :ok | {:error, term()}
  def forget(target, key, expected) do
    with :ok <- valid_key(key),
         true <- id?(expected) do
      update(target, key, false, fn slot, _floor -> withdraw(slot, expected) end)
    else
      false -> {:error, :invalid_source}
      error -> error
    end
  end

  # Checking the survivor outside the writer lock would allow two reviews
  # to retire each other's last copy. Only one slot ever needs a write.
  @doc false
  @spec withdraw_reviewed(target :: target(), row :: row(), peer :: row() | nil) ::
          :ok | {:error, term()}
  def withdraw_reviewed({:project, path}, row, peer) do
    Project.update(path, row["key"], false, fn slot, _ ->
      with {:ok, other} <- read_peer(path, peer),
           do: reviewed(slot, row, other, peer)
    end)
  end

  def withdraw_reviewed({:backend, _, _} = target, row, peer) do
    Backend.run(target, fn doc ->
      key = row["key"]
      slots = doc["slots"]
      other = peer && slots[peer["key"]]

      with {:ok, slot, :ok} <- reviewed(slots[key], row, other, peer),
           do: {:ok, %{doc | "slots" => Map.put(slots, key, slot)}, :ok}
    end)
  end

  defp read_peer(_path, nil), do: {:ok, nil}
  defp read_peer(path, peer), do: Project.read(path, peer["key"])

  defp reviewed(%{"active" => nil} = slot, row, _, _), do: withdraw(slot, row["entry_id"])

  defp reviewed(slot, row, other, peer) do
    now = System.os_time(:second)

    if matches?(slot, row, now) and (is_nil(peer) or matches?(other, peer, now)),
      do: withdraw(slot, row["entry_id"]),
      else: {:error, :conflict}
  end

  defp matches?(%{"active" => %{} = active}, row, now),
    do: live?(active, now) and Map.put(active, "scope", row["scope"]) == row

  defp matches?(_, _, _), do: false

  defp valid_key(key) when is_binary(key) and byte_size(key) in 1..64 do
    if Regex.match?(@key, key), do: :ok, else: {:error, :invalid_key}
  end

  defp valid_key(_), do: {:error, :invalid_key}
  defp id?(id), do: is_binary(id) and byte_size(id) in 1..256 and String.valid?(id)

  defp row(target, origin, %Entry{} = entry, key, excerpt) do
    with true <- id?(origin) and id?(entry.id) and Index.eligible?(entry),
         source_us = DateTime.to_unix(entry.at, :microsecond),
         true <- source_us <= System.os_time(:microsecond),
         {:ok, scope} <- scope(target, origin),
         {text, type_fields} <- fields(target, entry, origin),
         true <- valid_excerpt?(text, excerpt) and Index.valid_excerpt?(excerpt, entry) do
      {:ok,
       Map.merge(type_fields, %{
         "key" => key,
         "scope" => scope,
         "origin" => if(entry.meta["origin"] == "operator", do: "operator", else: "transcript"),
         "source_us" => source_us,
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
  defp scope({:backend, _, scope}, _id), do: {:ok, scope}
  defp scope(_target, _id), do: :error

  defp fields(_target, %Entry{type: :user, payload: payload}, _id),
    do: {payload["text"], %{"kind" => "decision"}}

  defp fields({:session, _}, %Entry{type: :tool_result, payload: %{"name" => "read"} = p}, id) do
    location = Map.take(p["arguments"] || %{}, ~w(path offset limit))

    observation = %{
      "kind" => "observation",
      "tool" => "read",
      "workspace_revision" => "session:" <> id
    }

    {p["output"], Map.merge(observation, location)}
  end

  defp fields(_target, _entry, _id), do: :error

  defp record(%{"active" => row} = slot, row, _previous, _floor), do: {:ok, slot, {:ok, row}}

  defp record(slot, row, previous, floor) do
    retired = get_in(slot, ["retired"]) || []
    current = get_in(slot, ["active", "entry_id"])
    history = retire(retired, current)

    cond do
      row["source_us"] <= floor -> {:error, :withdrawn}
      Contract.sha256(row["entry_id"]) in retired -> {:error, :withdrawn}
      previous != current or row["entry_id"] == current -> {:error, :conflict}
      length(history) >= @max_revisions -> {:error, :capacity}
      true -> {:ok, %{"active" => row, "retired" => history}, {:ok, row}}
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

  defp read_many({:backend, _, _} = target, keys) do
    Backend.run(target, fn doc ->
      {:ok, doc, {:ok, Enum.map(keys, &Map.get(doc["slots"], &1))}}
    end)
  end

  defp read_many({:session, session}, keys) do
    with {:ok, _, _, slots, _} <- document(session),
         do: {:ok, Enum.map(keys, &Map.get(slots, &1))}
  end

  defp read_many({:project, path}, [key]) do
    with {:ok, slot} <- Project.read(path, key), do: {:ok, [slot]}
  end

  defp read_many({:project, path}, keys), do: Project.read_many(path, keys)

  defp slots({:backend, _, _} = target) do
    Backend.run(target, fn doc -> {:ok, doc, {:ok, Map.values(doc["slots"])}} end)
  end

  defp slots({:session, session}) do
    with {:ok, _, _, slots, _} <- document(session), do: {:ok, Map.values(slots)}
  end

  defp slots({:project, path}), do: Project.list(path)

  defp update({:backend, _, _} = target, key, _create?, change) do
    Backend.run(target, fn doc ->
      slots = doc["slots"]

      with {:ok, slot, reply} <- change.(slots[key], doc["floor"]),
           true <- Map.has_key?(slots, key) or map_size(slots) < Project.limit() do
        {:ok, %{doc | "slots" => Map.put(slots, key, slot)}, reply}
      else
        false -> {:error, :capacity}
        error -> error
      end
    end)
  end

  defp update({:session, session}, key, _create?, change),
    do: update_session(session, key, change, 5)

  defp update({:project, path}, key, create?, change),
    do: Project.update(path, key, create?, change)

  defp update_session(_session, _key, _change, 0), do: {:error, :busy}

  defp update_session(session, key, change, attempts) do
    with {:ok, namespace, rev, slots, floor} <- document(session),
         before = Map.get(slots, key),
         {:ok, after_slot, reply} <- change.(before, floor),
         :ok <- room(slots, key),
         :ok <- commit(session, namespace, rev, {slots, floor}, key, before, after_slot) do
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

  defp commit(session, namespace, rev, {slots, floor}, key, _before, after_slot) do
    save(session, namespace, rev, Map.put(slots, key, after_slot), floor)
  end

  defp save(session, namespace, rev, slots, floor) do
    data = %{"version" => 1, "slots" => slots, "floor" => floor}
    with {:ok, _doc} <- Session.put_document(session, namespace, rev, data), do: :ok
  end

  @doc false
  @spec namespace(session_id :: String.t()) :: String.t()
  def namespace(session_id), do: "agent_memory/" <> Contract.sha256(session_id)

  defp document(session) do
    # Extension documents normally follow a fork's copied prefix. A new
    # namespace ensures that a fork cannot see or mutate its parent's notes.
    namespace = namespace(Session.id(session))

    case Session.document(session, namespace) do
      {:ok, %{revision: 0, value: nil}} ->
        {:ok, namespace, 0, %{}, 0}

      {:ok, %{revision: n, value: %{"version" => 1, "slots" => slots} = data}}
      when is_map(slots) ->
        {:ok, namespace, n, slots, Map.get(data, "floor", 0)}

      _invalid ->
        {:error, :invalid_document}
    end
  end
end
