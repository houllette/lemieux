defmodule Lemieux.A2A.Server.Recovery do
  @moduledoc false

  alias Lemieux.A2A.{Message, ProtoJSON}
  alias Lemieux.A2A.Task, as: A2ATask

  @doc "Encodes server state into the durable A2A journal structure."
  @spec serialize(
          tasks :: map(),
          replies :: map(),
          admitted :: non_neg_integer(),
          tenant :: String.t() | nil
        ) :: map()
  def serialize(tasks, replies, admitted, tenant) do
    %{
      "admitted" => admitted,
      "replies" => Map.values(replies),
      "tenant" => tenant,
      "tasks" =>
        Enum.map(tasks, fn {_id, tracked} ->
          %{
            "task" => A2ATask.to_json(tracked.task),
            "owner" => tracked.owner,
            "accepted" => tracked.accepted,
            "expires" => tracked.expires
          }
        end)
    }
  end

  @doc "Recovers retained tasks and admitted request counts from journal data."
  @spec recover(data :: term(), opts :: keyword()) ::
          {:ok, map(), non_neg_integer()}
          | {:error, :task_journal_tenant_mismatch | :invalid_task_journal}
  def recover(%{"tasks" => records, "admitted" => admitted} = data, opts)
      when is_list(records) and is_integer(admitted) and admitted >= 0 do
    if (records == [] and admitted == 0 and data["replies"] in [nil, []]) or
         data["tenant"] == opts[:tenant],
       do: Enum.reduce_while(records, {:ok, %{}, admitted}, &recover_record(&1, &2, opts)),
       else: {:error, :task_journal_tenant_mismatch}
  end

  def recover(_data, _opts), do: {:error, :invalid_task_journal}

  @doc "Recovers direct-reply idempotency receipts from journal data."
  @spec recover_replies(replies :: term()) :: {:ok, map()} | {:error, :invalid_task_journal}
  def recover_replies(replies) when is_list(replies) do
    Enum.reduce_while(replies, {:ok, %{}}, fn receipt, {:ok, acc} ->
      with %{
             "owner" => owner,
             "id" => id,
             "expires" => expires,
             "message" => msg,
             "digest" => digest
           }
           when is_binary(owner) and is_integer(expires) <- receipt,
           true <- valid_binding?({id, digest}),
           :ok <- Message.validate(msg) do
        {:cont, {:ok, Map.put(acc, {owner, id}, receipt)}}
      else
        _ -> {:halt, {:error, :invalid_task_journal}}
      end
    end)
  end

  def recover_replies(_replies), do: {:error, :invalid_task_journal}

  @doc "Builds a retained task tracking entry with no active session."
  @spec retained(
          task :: A2ATask.t(),
          owner :: String.t(),
          accepted :: map(),
          expires :: integer()
        ) :: map()
  def retained(task, owner, accepted, expires) do
    %{
      task: task,
      owner: owner,
      accepted: accepted,
      expires: expires,
      session: nil,
      output: "",
      render: nil,
      from: nil,
      awaiting: nil,
      question: nil,
      monitor: nil,
      guard: nil,
      timer: nil,
      watchers: %{},
      push: %{}
    }
  end

  @doc "Computes the retention expiry timestamp in milliseconds for server options."
  @spec expiry(opts :: keyword()) :: integer()
  def expiry(opts),
    do: System.system_time(:millisecond) + Keyword.get(opts, :retention_ms, 3_600_000)

  defp recover_record(record, {:ok, tasks, admitted}, opts) do
    with %{"task" => json, "owner" => owner, "expires" => expires}
         when is_binary(owner) and is_integer(expires) <- record,
         {:ok, task} <- A2ATask.from_json(json),
         accepted =
           Map.get_lazy(record, "accepted", fn ->
             Map.new(task.history, &{&1["messageId"], ProtoJSON.fingerprint(&1)})
           end),
         true <- is_map(accepted) and Enum.all?(accepted, &valid_binding?/1) do
      expires = if A2ATask.terminal?(task), do: expires, else: expiry(opts)
      task = recover_task(task)

      tracked = retained(task, owner, accepted, expires)
      {:cont, {:ok, Map.put(tasks, task.id, tracked), admitted}}
    else
      _ -> {:halt, {:error, :invalid_task_journal}}
    end
  end

  defp valid_binding?({id, digest}),
    do: is_binary(id) and id != "" and is_binary(digest) and byte_size(digest) == 64

  defp recover_task(task) do
    if A2ATask.terminal?(task),
      do: task,
      else: elem(A2ATask.transition(task, :failed, "Execution lost across server restart"), 1)
  end
end
