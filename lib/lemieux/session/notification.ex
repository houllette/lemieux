defmodule Lemieux.Session.Notification do
  @moduledoc false

  alias Lemieux.Session.Core
  alias Lemieux.Session.Document
  alias Lemieux.Session.Prompts
  alias Lemieux.Session.State

  @doc "Checks the notification identity, text bound and receipt identifiers."
  @spec validate(event :: term()) :: :ok | {:error, term()}
  def validate(%{"id" => id, "text" => text} = event)
      when is_binary(id) and byte_size(id) in 1..200 and is_binary(text) and
             byte_size(text) in 1..24_000,
      do:
        if(valid_receipts?(event["receipt_ids"]),
          do: Document.validate("lemieux.notification", event),
          else: {:error, :invalid_notification}
        )

  def validate(_event), do: {:error, :invalid_notification}

  defp valid_receipts?(nil), do: true

  defp valid_receipts?(ids) when is_list(ids) and length(ids) in 1..256,
    do:
      Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..200)) and
        length(Enum.uniq(ids)) == length(ids)

  defp valid_receipts?(_ids), do: false

  # The receipt is written before inference. After a crash between the receipt
  # and dispatch we prefer a visible result without an answer to spending twice.
  # Historical receipts never restore permission to continue.
  @doc "Checks for duplicate receipts and delivers a new notification only while idle."
  @spec deliver(state :: State.t(), event :: map(), opts :: keyword()) ::
          {:reply, :ok | :duplicate | {:error, term()}, State.t()}
  def deliver(state, event, opts) do
    receipts = event["receipt_ids"] || [event["id"]]
    seen = delivered_receipts(state)

    cond do
      MapSet.member?(seen, event["id"]) ->
        {:reply, :duplicate, state}

      Enum.all?(receipts, &MapSet.member?(seen, &1)) ->
        {:reply, :duplicate, state}

      Enum.any?(receipts, &MapSet.member?(seen, &1)) ->
        {:reply, {:error, :partial_duplicate}, state}

      Core.busy?(state) ->
        {:reply, {:error, :busy}, state}

      state.time_limit == :expired and opts[:follow_up] == true ->
        {:reply, {:error, :deadline_exceeded}, state}

      true ->
        accept(state, event, opts)
    end
  end

  defp delivered_receipts(state) do
    Enum.reduce(state.reversed_entries, MapSet.new(), &collect_receipts(&1, state.id, &2))
  end

  defp collect_receipts(
         %{
           type: :extension_state,
           payload: %{"namespace" => "lemieux.notification", "value" => value}
         },
         session_id,
         seen
       ) do
    if value["session_id"] == session_id do
      seen = if is_binary(value["id"]), do: MapSet.put(seen, value["id"]), else: seen
      Enum.into(value["receipt_ids"] || [], seen)
    else
      seen
    end
  end

  defp collect_receipts(
         %{
           type: :tool_result,
           payload: %{"error" => false, "metadata" => %{"notification_receipt_ids" => ids}}
         },
         _session_id,
         seen
       )
       when is_list(ids),
       do: Enum.into(ids, seen)

  defp collect_receipts(_entry, _session_id, seen), do: seen

  defp accept(state, event, opts) do
    follow_up? = Keyword.get(opts, :follow_up, false) == true
    value = Map.merge(event, %{"session_id" => state.id, "follow_up" => follow_up?})

    payload = %{
      "version" => 1,
      "namespace" => "lemieux.notification",
      "revision" => state.next_seq + 1,
      "value" => value
    }

    state = Core.append(state, {:extension_state, payload, nil})
    state = if follow_up?, do: Prompts.start_notification_hook(state, event, opts), else: state
    {:reply, :ok, state}
  end
end
