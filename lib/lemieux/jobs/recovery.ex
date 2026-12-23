defmodule Lemieux.Jobs.Recovery do
  @moduledoc false
  alias Lemieux.Entry
  alias Lemieux.Jobs.Journal
  alias Lemieux.Store
  alias Lemieux.Transcript

  # Assess the whole job before writing any session. Preserve every unknown
  # key for the host without retaining pages of provider or tool output.
  defp assess(journal, id, initial, reducer) do
    result =
      Journal.reduce(journal, "effect-" <> id <> "-", {[], initial}, fn record, {unknown, acc} ->
        if record.value["status"] == "started" and not retryable?(record.value["effect"]),
          do: {[record.key | unknown], acc},
          else: {unknown, reducer.(record, acc)}
      end)

    case result do
      {:ok, {[], acc}} -> {:ok, acc}
      {:ok, {unknown, _acc}} -> {:error, {:unresolved_effects, Enum.reverse(unknown)}}
      error -> error
    end
  end

  @doc "Checks a proposed recovery cost against journaled spending."
  @spec validate_cost(journal :: Journal.t(), id :: String.t(), cost :: number()) ::
          :ok | {:error, term()}
  def validate_cost(journal, id, cost) do
    with {:ok, measured} <- assess(journal, id, 0, &add_cost/2) do
      if cost + 0.000001 >= measured, do: :ok, else: {:error, :invalid_accounting}
    end
  end

  defp add_cost(%{value: %{"status" => "completed", "result" => result}}, total) do
    cost = result["cost_usd"] || result["cost"]["usd"]
    if is_number(cost), do: total + cost, else: total
  end

  defp add_cost(_record, total), do: total

  @doc "Checks whether an interrupted effect can be retried."
  @spec retryable?(effect :: map()) :: boolean()
  def retryable?(%{"kind" => "tool", "descriptor" => descriptor}) do
    effects = descriptor["effects"]

    (effects["class"] in ["read", "attention"] and
       (not is_map(effects["external_cost"]) or effects["external_cost"]["maximum_usd"] == 0) and
       descriptor["origin"]["type"] != "mcp") or
      (effects["idempotent"] == true and effects["retryable"] == true)
  end

  def retryable?(_effect), do: false

  @doc "Checks that a reconciliation decision is valid for the pending effect."
  @spec valid_reconciliation?(effect :: map(), decision :: map()) :: boolean()
  def valid_reconciliation?(_effect, %{"status" => "not_run"}), do: true

  def valid_reconciliation?(%{"kind" => "tool"} = effect, %{"result" => result})
      when is_map(result) do
    result["call_id"] == effect["call_id"] and result["name"] == effect["name"] and
      is_binary(result["output"]) and is_boolean(result["error"])
  end

  def valid_reconciliation?(%{"kind" => "provider"} = effect, %{"result" => result})
      when is_map(result) do
    is_list(result["entries"]) and result["entries"] != [] and
      Enum.all?(result["entries"], &valid_provider_entry?(&1, effect["request_id"]))
  end

  def valid_reconciliation?(_effect, _decision), do: false

  defp valid_provider_entry?(%{"type" => type, "payload" => payload} = entry, request_id)
       when type in ["assistant", "error"] and is_map(payload) do
    payload["request_id"] == request_id and
      (is_nil(entry["usage"]) or is_map(entry["usage"]))
  end

  defp valid_provider_entry?(_entry, _request_id), do: false

  @doc "Repairs journal state from stored session evidence."
  @spec repair(journal :: Journal.t(), job :: map(), store :: Store.t()) :: :ok | {:error, term()}
  def repair(journal, job, store) do
    with {:ok, grouped} <- assess(journal, job["id"], %{}, &group_receipt/2) do
      repair_sessions(job["sessions"], grouped, journal, store)
    end
  end

  defp repair_sessions(sessions, grouped, journal, store) do
    Enum.reduce_while(sessions, :ok, fn id, :ok ->
      case repair_session(store, id, journal, Map.get(grouped, id, [])) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Most effects already have a transcript entry. Keep only the identity
  # needed to check that, then fetch missing results at the scanned revision.
  defp group_receipt(%{value: value} = record, grouped) do
    target = target(value)
    note? = value["status"] in ["completed", "not_run"] and Map.has_key?(value, "evidence")

    if target || note? do
      receipt = %{
        key: record.key,
        revision: record.revision,
        at: value["started_at"],
        target: target,
        note?: note?
      }

      Map.update(grouped, value["effect"]["session_id"], [receipt], &[receipt | &1])
    else
      grouped
    end
  end

  defp target(%{
         "status" => "completed",
         "effect" => %{"kind" => "provider", "purpose" => "turn", "request_id" => id}
       }),
       do: {:request, id}

  defp target(%{
         "status" => "completed",
         "effect" => %{"kind" => "tool", "wave_id" => wave, "call_id" => id}
       }),
       do: {:call, wave, id}

  defp target(_value), do: nil

  defp repair_session(store, session_id, journal, receipts) do
    case Store.lock(store, session_id) do
      {:ok, lock} when not is_nil(lock) ->
        try do
          case Store.read(store, session_id) do
            {:ok, entries} -> repair_entries(store, session_id, entries, journal, receipts)
            {:error, :not_found} -> :ok
            error -> error
          end
        after
          Store.unlock(store, session_id, lock)
        end

      {:ok, nil} ->
        {:error, :transcript_lock_required}

      error ->
        error
    end
  end

  defp repair_entries(store, session_id, entries, journal, receipts) do
    index = %{
      parent: nil,
      requests: MapSet.new(),
      notes: MapSet.new(),
      wave: nil,
      calls: MapSet.new(),
      added: []
    }

    index = Enum.reduce(entries, index, &index_entry/2)

    receipts
    |> Enum.sort_by(&{&1.at, &1.key})
    |> Enum.reduce_while({:ok, index}, fn receipt, {:ok, current} ->
      case repair_receipt(journal, receipt, current) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, updated} -> Store.append(store, session_id, Enum.reverse(updated.added))
      error -> error
    end
  end

  defp index_entry(entry, index) do
    index = %{index | parent: entry}

    case entry.type do
      :assistant ->
        calls = Transcript.unanswered_calls([entry])

        %{
          index
          | wave: entry.id,
            calls: MapSet.new(calls, & &1.id),
            requests: MapSet.put(index.requests, entry.payload["request_id"])
        }

      :tool_result ->
        %{index | calls: MapSet.delete(index.calls, entry.payload["call_id"])}

      :error ->
        %{index | wave: nil, requests: MapSet.put(index.requests, entry.payload["request_id"])}

      :system ->
        %{index | notes: MapSet.put(index.notes, entry.payload["reconciled_effect"])}

      type when type in [:user, :request, :cancelled, :compaction] ->
        %{index | wave: nil}

      _other ->
        index
    end
  end

  # A vendor call id can repeat in later waves. A result can only answer a
  # call on the same assistant entry while that wave is still open.
  defp missing?({:call, wave, id}, index),
    do: index.wave == wave and MapSet.member?(index.calls, id)

  defp missing?({:request, id}, index), do: not MapSet.member?(index.requests, id)
  defp missing?(nil, _index), do: false

  defp repair_receipt(journal, receipt, index) do
    missing? = missing?(receipt.target, index)
    note? = receipt.note? and not MapSet.member?(index.notes, receipt.key)

    if missing? or note? do
      restore_receipt(journal, receipt, index, missing?, note?)
    else
      {:ok, index}
    end
  end

  defp restore_receipt(journal, receipt, index, missing?, note?) do
    with {:ok, record} <- Journal.read(journal, receipt.key),
         :ok <- check_revision(receipt, record) do
      index =
        if missing?, do: append_result(index, receipt.target, record.value["result"]), else: index

      {:ok, if(note?, do: append_note(index, record), else: index)}
    end
  end

  defp check_revision(%{revision: revision}, %{revision: revision}), do: :ok
  defp check_revision(_receipt, _record), do: {:error, :conflict}

  defp append_result(index, {:call, _, _}, result),
    do: append_entry(index, :tool_result, result, nil)

  defp append_result(index, {:request, _}, result) do
    Enum.reduce(result["entries"] || [], index, fn item, current ->
      append_entry(current, entry_type(item["type"]), item["payload"], item["usage"])
    end)
  end

  defp append_entry(index, type, payload, usage) do
    parent = index.parent

    entry =
      Entry.new(type, payload,
        parent: parent,
        seq: if(parent, do: parent.seq + 1, else: 0),
        usage: usage
      )

    index_entry(entry, %{index | added: [entry | index.added]})
  end

  # Preserve an unknown outcome already recorded before the host fenced
  # the session. A second tool result would violate provider call pairing.
  defp append_note(index, %{key: key, value: value}) do
    text =
      reconciliation_text(value["status"], key) <>
        JSON.encode!(%{
          "effect" => value["effect"],
          "result" => value["result"],
          "evidence" => value["evidence"]
        })

    append_entry(index, :system, %{"reconciled_effect" => key, "text" => text}, nil)
  end

  defp reconciliation_text("completed", key),
    do: "The current host verified the completed effect #{key}. Do not repeat it. "

  defp reconciliation_text("not_run", key),
    do:
      "The current host verified that effect #{key} did not execute. Any retry requires current policy and admission. "

  defp entry_type("assistant"), do: :assistant
  defp entry_type("error"), do: :error

  @doc "Determines why a recovered job stopped using its journal and entries."
  @spec stop_reason(journal :: Journal.t(), job :: map(), entries :: [Entry.t()]) ::
          {:ok, atom() | nil} | {:error, term()}
  def stop_reason(journal, %{"recover" => true} = job, entries) do
    latest =
      Enum.reduce(entries, nil, fn
        %Entry{type: type} = entry, _
        when type in [:user, :request, :assistant, :tool_result, :error, :cancelled] ->
          entry

        _other, last ->
          last
      end)

    case latest do
      %Entry{type: :assistant, payload: %{"request_id" => id}} ->
        provider_stop(journal, job, id)

      _unfinished ->
        {:ok, nil}
    end
  end

  def stop_reason(_journal, _job, _entries), do: {:ok, nil}

  defp provider_stop(journal, job, id) do
    effect = %{"kind" => "provider", "session_id" => job["session_id"], "request_id" => id}

    case Journal.read(journal, Journal.effect_key(job["id"], effect)) do
      {:ok, %{value: %{"status" => "completed"} = value}} ->
        {:ok, reason(value["result"]["stop_reason"])}

      {:ok, _unfinished} ->
        {:ok, nil}

      {:error, :not_found} ->
        {:ok, nil}

      error ->
        error
    end
  end

  defp reason("stop"), do: :stop
  defp reason("length"), do: :length
  defp reason("error"), do: :error
  defp reason(_reason), do: nil

  @doc "Collects unsettled effects from the named sessions."
  @spec pending(store :: Store.t(), sessions :: [String.t()]) :: {:ok, [map()]} | {:error, term()}
  def pending(store, sessions) do
    Enum.reduce_while(sessions, {:ok, []}, fn id, {:ok, acc} ->
      case Store.read(store, id) do
        {:ok, entries} ->
          pending = entries |> Enum.reduce(%{}, &pending_entry(&1, &2, id)) |> Map.values()
          {:cont, {:ok, Enum.reverse(pending, acc)}}

        {:error, :not_found} ->
          {:cont, {:ok, acc}}

        {:error, reason} ->
          {:halt, {:error, {:pending_unavailable, id, reason}}}
      end
    end)
    |> case do
      {:ok, pending} -> {:ok, Enum.reverse(pending)}
      error -> error
    end
  end

  defp pending_entry(%Entry{type: :approval, payload: payload}, pending, id) do
    if payload["status"] == "pending",
      do: Map.put(pending, payload["call_id"], Map.put(payload, "session_id", id)),
      else: Map.delete(pending, payload["call_id"])
  end

  defp pending_entry(%Entry{type: :tool_result, payload: payload}, pending, _id),
    do: Map.delete(pending, payload["call_id"])

  defp pending_entry(_entry, pending, _id), do: pending
end
