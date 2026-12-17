defmodule Lemieux.A2A.SSE do
  @moduledoc """
  Incremental, bounded SSE framing for A2A JSON-RPC and HTTP+JSON. Enumerate
  `Lemieux.A2A.Handler.responses/2` to manage task snapshots and artifact
  chunks. Use `frame/1` directly for HTTP+JSON. For JSON-RPC first wrap each
  response with `Lemieux.A2A.JSONRPC.reply/2`. EOF during an active task is
  an incomplete response.
  """
  alias Lemieux.A2A.{JSONRPC, ProtoJSON, Task}
  @doc "The first frame of a stream: the whole task, answering request `id`."
  @spec snapshot(id :: term(), task :: Task.t()) :: String.t()
  def snapshot(id, task), do: frame(JSONRPC.reply(id, %{"task" => Task.to_json(task)}))

  @doc """
  The frame for one server update: `{:status, task}` becomes a status update,
  and `{:delta, text}` an artifact update that appends `text` to the task's
  artifact.
  """
  @spec event(id :: term(), task :: Task.t(), event :: term()) :: String.t()
  def event(id, task, event), do: frame(JSONRPC.reply(id, response(task, event)))

  @doc "Converts a mailbox update to a StreamResponse for every standard binding."
  @spec response(task :: Task.t(), event :: term()) :: map()
  def response(task, {:status, updated}) do
    json = Task.to_json(updated)

    %{
      "statusUpdate" => %{
        "taskId" => task.id,
        "contextId" => task.context_id,
        "status" => json["status"],
        "metadata" => json["metadata"]
      }
    }
  end

  def response(task, {:delta, text}), do: response(task, {:delta, text, true, false})

  def response(task, {:delta, text, append, last}) do
    artifact = %{"artifactId" => "#{task.id}:0", "parts" => [%{"text" => text}]}
    response(task, {:artifact, artifact, append, last})
  end

  def response(task, {:artifact, artifact, append, last}) do
    %{
      "artifactUpdate" => %{
        "taskId" => task.id,
        "contextId" => task.context_id,
        "artifact" => artifact,
        "append" => append,
        "lastChunk" => last
      }
    }
  end

  @doc "One SSE `data:` frame holding `envelope`."
  @spec frame(envelope :: map()) :: String.t()
  def frame(envelope), do: "data: " <> JSON.encode!(envelope) <> "\n\n"

  # CRLF is one line ending. Every other pair of CR, LF and CRLF
  # terminates an event. Splitting the wire bytes leaves a single trailing
  # CR intact until it is clear whether the next packet starts with LF.
  @lines ["\r\n", "\r", "\n"]
  @boundaries for first <- @lines,
                  second <- @lines,
                  first <> second != "\r\n",
                  do: first <> second

  @doc """
  Parses SSE input as it arrives.

  Appends `chunk` to the `buffer` the previous call returned and answers the
  complete JSON-RPC envelopes so far with the new buffer. A frame larger than
  `max_bytes`, finished or not, is an error rather than an allocation.
  """
  @spec feed(buffer :: binary(), chunk :: binary(), max_bytes :: pos_integer()) ::
          {:ok, binary(), [map()]} | {:error, String.t()}
  def feed(buffer, chunk, max_bytes), do: feed(buffer, chunk, max_bytes, :jsonrpc)

  @doc "Parses SSE frames for JSON-RPC envelopes or raw HTTP+JSON stream responses."
  @spec feed(buffer :: binary(), chunk :: binary(), max_bytes :: pos_integer(), binding :: atom()) ::
          {:ok, binary(), [map()]} | {:error, String.t()}
  def feed(buffer, chunk, max_bytes, binding) do
    parts = :binary.split(buffer <> chunk, @boundaries, [:global])
    # A packet may start with the LF completing an already dispatched
    # blank line. A leading empty line contributes no event data.
    tail = parts |> List.last() |> String.trim_leading("\n")
    frames = Enum.drop(parts, -1)

    if byte_size(tail) > max_bytes or Enum.any?(frames, &(byte_size(&1) > max_bytes)) do
      {:error, "SSE frame exceeds limit"}
    else
      case Enum.reduce_while(frames, {:ok, tail, []}, &parse_frame(&1, &2, binding)) do
        {:ok, buffer, parsed} -> {:ok, buffer, Enum.reverse(parsed)}
        error -> error
      end
    end
  end

  defp parse_frame(frame, {:ok, tail, parsed}, binding) do
    data =
      frame
      |> String.replace_prefix("\uFEFF", "")
      |> :binary.split(@lines, [:global])
      |> Enum.flat_map(fn
        "data" -> [""]
        "data:" <> value -> [String.replace_prefix(value, " ", "")]
        _ -> []
      end)
      |> Enum.join("\n")

    case decode(data, binding) do
      :empty -> {:cont, {:ok, tail, parsed}}
      {:ok, event} when is_map(event) -> {:cont, {:ok, tail, [event | parsed]}}
      _ -> {:halt, {:error, "invalid SSE frame"}}
    end
  end

  defp decode("", _), do: :empty
  defp decode(data, :jsonrpc), do: JSONRPC.decode(data)
  defp decode(data, :http_json), do: ProtoJSON.decode(data)
end
