defmodule Lemieux.A2A.Transport.StreamResponse do
  @moduledoc false

  alias Lemieux.A2A.{GRPC, JSONRPC, Message, ProtoJSON, SSE, Task}

  @doc "Consumes a chunk and retains incomplete frames for the next read."
  @spec consume(state :: map(), chunk :: binary(), request :: map(), opts :: keyword()) :: tuple()
  def consume(state, chunk, request, opts) do
    max = Keyword.get(opts, :max_frame_bytes, 256_000)

    with {:ok, tail, frames} <- feed(request.binding, state.buffer, chunk, max),
         {:ok, task} <- reduce(frames, state.task, request, opts) do
      {:ok, %{state | buffer: tail, task: task, bytes: state.bytes + byte_size(chunk)}}
    end
  end

  defp feed(:grpc, buffer, chunk, max), do: GRPC.feed(buffer, chunk, max)
  defp feed(binding, buffer, chunk, max), do: SSE.feed(buffer, chunk, max, binding)

  defp reduce(frames, task, request, opts) do
    Enum.reduce_while(frames, {:ok, task}, fn frame, {:ok, previous} ->
      with {:ok, result} <- unwrap(frame, request, opts),
           {:ok, updated, event} <- update(result, previous),
           :ok <- matches(updated, request) do
        notify(opts[:stream], updated, event)
        {:cont, {:ok, updated}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp notify(_, _, {:delta, ""}), do: :ok

  defp notify(pid, updated, event) when is_pid(pid),
    do: send(pid, {:a2a, response_id(updated), event})

  defp notify(_, _, _), do: :ok

  @doc "Extracts a response from a frame using the original request binding."
  @spec unwrap(frame :: map() | binary(), request :: map(), opts :: keyword()) :: tuple()
  def unwrap(%{"id" => id} = envelope, %{binding: :jsonrpc, id: id, operation: op}, opts) do
    with {:ok, value} <- JSONRPC.result(envelope, opts), do: output(op, value)
  end

  def unwrap(_envelope, %{binding: :jsonrpc}, _),
    do: {:error, "JSON-RPC response id does not match request"}

  def unwrap(message, %{binding: :grpc, operation: op}, _), do: GRPC.decode(op, :output, message)
  def unwrap(event, %{binding: :http_json, operation: op}, _), do: output(op, event)

  # Signatures cover the exact wire representation. Validate before projecting a card.
  defp output(:get_extended_agent_card, json), do: {:ok, json}
  defp output(:delete_task_push_notification_config, nil), do: {:ok, %{}}
  defp output(operation, json), do: ProtoJSON.output(operation, json)

  @doc "Checks whether the stream delivered a terminal task or a standalone message."
  @spec finished?(value :: term()) :: boolean()
  def finished?(%Task{} = task), do: not Task.active?(task)
  def finished?(%{"messageId" => _id}), do: true
  def finished?(_), do: false

  defp response_id(%Task{id: id}), do: id
  defp response_id(message), do: message["taskId"] || message["messageId"]

  @doc "Checks response identity against the requested task and context."
  @spec matches(response :: Task.t() | map(), request :: map()) :: :ok | {:error, String.t()}
  def matches(%Task{id: id, context_id: context}, request) do
    if request.task_id in [nil, id] and request.context_id in [nil, context],
      do: :ok,
      else: {:error, "task identity does not match request"}
  end

  def matches(message, request) do
    if request.operation != :subscribe_to_task and message["role"] == "ROLE_AGENT" and
         request.context_id in [nil, message["contextId"]] and
         request.task_id in [nil, message["taskId"]],
       do: :ok,
       else: {:error, "invalid message identity"}
  end

  # An interrupted snapshot can be the start of a subscription. The next
  # status may arrive when a different connection answers the question.
  defp closed?(%Task{} = task), do: Task.terminal?(task)
  defp closed?(other), do: finished?(other)

  defp update(event, previous) when is_map(event) do
    payload = Map.take(event, ~w(task message statusUpdate artifactUpdate))

    if map_size(payload) == 1 and not closed?(previous),
      do: apply_event(payload, previous),
      else: {:error, :invalid_stream_event}
  end

  defp update(_, _), do: {:error, :invalid_stream_event}

  defp apply_event(%{"message" => message}, nil) do
    with :ok <- Message.validate(message), do: {:ok, message, {:message, message}}
  end

  defp apply_event(%{"task" => json}, nil) do
    with {:ok, task} <- Task.from_json(json), do: {:ok, task, {:status, task}}
  end

  # Some bindings permit a final snapshot. A second task must never replace
  # the one the caller is watching, even on a correctly correlated envelope.
  defp apply_event(%{"task" => json}, %Task{id: id, context_id: context}) do
    with {:ok, %Task{id: ^id, context_id: ^context} = task} <- Task.from_json(json),
         true <- finished?(task) do
      {:ok, task, {:status, task}}
    else
      _ -> {:error, :invalid_final_snapshot}
    end
  end

  defp apply_event(
         %{
           "statusUpdate" => %{"taskId" => id, "contextId" => context, "status" => status} = event
         },
         %Task{id: id, context_id: context} = task
       )
       when is_binary(context) do
    with true <- Message.optional?(event, "metadata", &is_map/1),
         json = Task.to_json(task) |> Map.put("status", status),
         json = Map.update!(json, "metadata", &Map.merge(&1, Map.get(event, "metadata", %{}))),
         {:ok, updated} <- Task.from_json(json) do
      {:ok, updated, {:status, updated}}
    else
      _ -> {:error, :invalid_status_update}
    end
  end

  defp apply_event(
         %{
           "artifactUpdate" =>
             %{"taskId" => id, "contextId" => context, "artifact" => artifact} = event
         },
         %Task{id: id, context_id: context} = task
       )
       when is_binary(context) do
    fields = [{"append", &is_boolean/1}, {"lastChunk", &is_boolean/1}, {"metadata", &is_map/1}]

    with true <- Message.fields?(event, fields),
         true <- Task.valid_artifact?(artifact) do
      updated = add_artifact(task, artifact, event["append"])
      {:ok, updated, artifact_event(artifact, event)}
    else
      _ -> {:error, :invalid_artifact_update}
    end
  end

  defp apply_event(_, _), do: {:error, :invalid_stream_event}

  defp add_artifact(task, artifact, append) do
    artifacts = Task.artifacts(task)
    index = Enum.find_index(artifacts, &(&1["artifactId"] == artifact["artifactId"]))

    updated =
      cond do
        is_nil(index) -> artifacts ++ [artifact]
        append == true -> List.update_at(artifacts, index, &combine(&1, artifact))
        true -> List.replace_at(artifacts, index, artifact)
      end

    %{task | artifacts: updated}
  end

  defp combine(previous, %{"parts" => [%{"text" => ""} = part]} = artifact)
       when map_size(part) == 1,
       do: Map.merge(previous, Map.delete(artifact, "parts"))

  defp combine(previous, artifact) do
    previous |> Map.merge(artifact) |> Map.put("parts", previous["parts"] ++ artifact["parts"])
  end

  defp artifact_event(artifact, event) do
    if Message.text_only?(artifact),
      do: {:delta, Enum.map_join(artifact["parts"], "", & &1["text"])},
      else: {:artifact, artifact, event["append"] == true, event["lastChunk"] == true}
  end
end
