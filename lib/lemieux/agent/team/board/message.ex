defmodule Lemieux.Agent.Team.Board.Message do
  @moduledoc false

  alias Lemieux.Agent.Team.Policy

  @kinds ~w(message result blocked task decision evidence question handoff progress review)
  @fields ~w(to topic text kind task_id reply_to evidence)
  @max_text 4096
  @topic ~r/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}\z/

  @doc "Fields shared by the lead's and the members' team tools."
  @spec properties() :: map()
  def properties do
    string = %{"type" => "string"}

    %{
      "to" =>
        Map.put(
          string,
          "description",
          "Direct recipient name (including lead), or omit for a topic."
        ),
      "topic" =>
        Map.put(
          string,
          "description",
          "Public topic such as team or api. Omit for direct messages. Up to 64 letters, digits, _, ., : or -."
        ),
      "text" =>
        Map.put(
          string,
          "description",
          "Required for action message. Include exactly one of to or topic. Up to #{@max_text} UTF-8 bytes."
        ),
      "key" =>
        Map.put(string, "description", "Reuse this sender's key on a retry of the same message."),
      "task_id" => string,
      "kind" => Map.put(string, "enum", @kinds),
      "reply_to" =>
        Map.put(string, "description", "Message ID in the same topic or direct conversation."),
      "evidence" => %{"type" => "array", "items" => string, "maxItems" => 8},
      "after" => %{
        "type" => "integer",
        "minimum" => 0,
        "description" => "Continue after this sequence."
      }
    }
  end

  @doc "Validates authored fields only. The coordinator supplies the identity and sequence."
  @spec parse(attrs :: map()) :: {:ok, map()} | {:error, atom()}
  def parse(attrs) do
    data =
      attrs
      |> Map.take(@fields)
      |> Map.reject(fn {_field, value} -> is_nil(value) end)
      |> Map.put_new("kind", "message")

    if valid?(data) and optional?(attrs["key"], 200),
      do: {:ok, data},
      else: {:error, :invalid_message}
  end

  @doc "Rechecks the message shape and original destination when replaying the journal."
  @spec stored?(message :: map(), audience :: list(), key :: term()) :: boolean()
  def stored?(message, audience, key) when map_size(message) <= 10 and length(audience) <= 8 do
    data = Map.drop(message, ~w(id seq from))

    with {:ok, ^data} <- parse(Map.put(message, "key", key)),
         true <- Enum.all?([message["from"] | audience], &participant?/1),
         false <- message["from"] in audience do
      if data["to"], do: audience == [data["to"]], else: audience == Enum.uniq(audience)
    else
      _ -> false
    end
  end

  def stored?(_message, _audience, _key), do: false

  @doc "The lead is reserved. Other journal identities must be valid member names."
  @spec participant?(name :: term()) :: boolean()
  def participant?(name), do: name == "lead" or Policy.name?(name)

  defp valid?(data) do
    Policy.text?(data["text"], @max_text) and data["kind"] in @kinds and
      optional?(data["reply_to"], 200) and optional?(data["task_id"], 128) and
      evidence?(data["evidence"]) and destination?(data["to"], data["topic"])
  end

  defp destination?(nil, topic), do: topic?(topic)
  defp destination?(name, nil), do: Policy.text?(name, 128)
  defp destination?(_name, _topic), do: false

  @doc "True for a bounded topic identifier."
  @spec topic?(topic :: term()) :: boolean()
  def topic?(topic),
    do: is_binary(topic) and byte_size(topic) <= 64 and Regex.match?(@topic, topic)

  defp evidence?(nil), do: true

  defp evidence?(refs),
    do: is_list(refs) and length(refs) <= 8 and Enum.all?(refs, &Policy.text?(&1, 256))

  defp optional?(value, max), do: is_nil(value) or Policy.text?(value, max)
end
