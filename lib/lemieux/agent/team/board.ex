defmodule Lemieux.Agent.Team.Board do
  @moduledoc """
  **Experimental.** Not part of the stable public API.

  A team coordinator's in-memory view of messages in the lead's transcript.

  The coordinator serializes calls. Each mutation appends one small event
  before it becomes visible. Replay reconstructs each audience at send time,
  so a late subscription never wakes an agent for old posts and unsubscribing
  cannot erase unread work. The outbox and the recipient inboxes are views
  over the same durable fact. The live roster is supplied on each command.

  Only the host can acknowledge delivery. Reading a thread or inspecting a
  teammate does not advance their cursor. A receipt describes delivery to a
  session and makes no claim that a model acted on the message.
  """

  alias Lemieux.Agent.Team.Board.Message
  alias Lemieux.Entry
  alias Lemieux.ID
  alias Lemieux.Session

  @namespace "lemieux.team.board"
  @page 8
  @bytes 16_384
  @default_topics ["team"]
  @reads ~w(inbox outbox board)
  @subscriptions ~w(subscribe unsubscribe)

  @enforce_keys [:lead_id, :team_id]
  defstruct [
    :lead_id,
    :team_id,
    revision: 0,
    peer_messages: %{"sent" => 0, "delivered" => 0},
    topics: %{},
    cursors: %{},
    records: [],
    keys: %{},
    index: %{},
    queues: %{}
  ]

  @type t :: %__MODULE__{
          lead_id: String.t(),
          team_id: String.t(),
          revision: non_neg_integer(),
          peer_messages: map(),
          topics: map(),
          cursors: map(),
          records: [{map(), [String.t()]}],
          keys: map(),
          index: map(),
          queues: map()
        }

  @doc "Board operations a team tool can offer."
  @spec actions() :: [String.t()]
  def actions, do: ["message"] ++ @subscriptions ++ @reads

  @doc "JSON schema properties for board actions."
  @spec properties() :: map()
  defdelegate properties(), to: Message

  @doc "Projects chronological entries for this lead and run without dispatching work."
  @spec restore(lead_id :: String.t(), team_id :: String.t(), entries :: [Entry.t()]) :: t()
  def restore(lead_id, team_id, entries),
    do: Enum.reduce(entries, %__MODULE__{lead_id: lead_id, team_id: team_id}, &restore_entry/2)

  defp restore_entry(
         %{
           type: :extension_state,
           payload: %{"namespace" => @namespace, "revision" => seq, "value" => event}
         },
         board
       )
       when is_integer(seq) and seq > board.revision do
    # A fork and a second run share the namespace's previous revision only.
    restore_event(%{board | revision: seq}, event)
  end

  defp restore_entry(_entry, board), do: board

  defp restore_event(board, %{"lead_id" => lead, "team_id" => team} = event)
       when board.lead_id == lead and board.team_id == team do
    if replayable?(board, event), do: record(board, event), else: board
  end

  defp restore_event(board, _event), do: board

  # Extension documents are opaque to the store. An unreadable body must
  # never become an undeliverable item at the head of every later batch.
  defp replayable?(
         board,
         %{
           "message" => %{"seq" => seq, "id" => "team:" <> id} = message,
           "audience" => audience,
           "key" => key
         } = event
       )
       when map_size(event) == 5 and seq == board.revision and is_list(audience) do
    ID.timestamp(id) != :error and Message.stored?(message, audience, key) and
      size(message) <= @bytes - 2 and not Map.has_key?(board.index, message["id"]) and
      not Map.has_key?(board.keys, {message["from"], key}) and
      thread(board, message["from"], message) == :ok
  end

  defp replayable?(_board, %{"member" => name, "topics" => topics} = event)
       when map_size(event) == 4 and is_list(topics),
       do:
         Message.participant?(name) and length(topics) <= 16 and
           Enum.all?(topics, &Message.topic?/1) and topics == Enum.uniq(topics)

  defp replayable?(board, %{"member" => name, "through" => seq} = event)
       when map_size(event) == 4 and is_integer(seq),
       do: Message.participant?(name) and Enum.any?(pending(board, name), &(&1["seq"] == seq))

  defp replayable?(_board, _other), do: false

  @doc "Validates a command against the supplied membership and commits any change."
  @spec command(
          lead :: pid(),
          board :: t(),
          sender :: String.t(),
          attrs :: map(),
          roster :: map()
        ) ::
          {:ok, t(), map()} | {:error, term()}
  def command(lead, board, sender, attrs, roster) do
    if known?(roster, sender),
      do: dispatch(lead, board, sender, attrs, roster),
      else: {:error, :unknown_member}
  end

  defp dispatch(lead, board, sender, %{"action" => "message"} = attrs, roster) do
    with {:ok, data} <- Message.parse(attrs),
         {:ok, audience} <- recipients(board, roster, sender, data),
         :ok <- thread(board, sender, data) do
      post(lead, board, sender, data, {audience, attrs["key"]})
    end
  end

  defp dispatch(lead, board, sender, %{"action" => action} = attrs, roster)
       when action in @subscriptions do
    cond do
      independent?(roster, sender) -> {:error, :independent_review}
      not Message.topic?(attrs["topic"]) -> {:error, :invalid_topic}
      true -> subscribe(lead, board, sender, attrs["topic"], action)
    end
  end

  defp dispatch(_lead, board, sender, %{"action" => action} = attrs, roster)
       when action in @reads do
    independent? = independent?(roster, sender)

    cond do
      action == "board" and independent? ->
        {:error, :independent_review}

      not valid_page?(attrs) ->
        {:error, :invalid_page}

      true ->
        records = Stream.filter(board.records, &visible?(&1, action, sender))
        page = page(records, attrs)
        topics = if independent?, do: [], else: topics(board, sender)
        {:ok, board, Map.merge(page, %{"cursor" => cursor(board, sender), "topics" => topics})}
    end
  end

  defp dispatch(_lead, _board, _sender, _attrs, _roster), do: {:error, :invalid_board_action}

  defp known?(roster, name), do: name == "lead" or Map.has_key?(roster, name)
  defp independent?(roster, name), do: match?(%{"independent" => true}, roster[name])

  defp recipients(_board, roster, sender, %{"to" => target}) do
    cond do
      not known?(roster, target) ->
        {:error, :unknown_member}

      sender == target ->
        {:error, :self_message}

      "lead" in [sender, target] ->
        {:ok, [target]}

      independent?(roster, sender) or independent?(roster, target) ->
        {:error, :independent_review}

      true ->
        {:ok, [target]}
    end
  end

  defp recipients(board, roster, sender, %{"topic" => topic}) do
    if independent?(roster, sender) do
      {:error, :independent_review}
    else
      names =
        for name <- ["lead" | Map.keys(roster)],
            name != sender,
            not independent?(roster, name),
            topic in topics(board, name),
            do: name

      {:ok, Enum.sort(Enum.uniq(names))}
    end
  end

  defp thread(board, sender, %{"reply_to" => parent} = data) do
    topic = data["topic"]

    case board.index[parent] do
      {%{"topic" => ^topic}, _} ->
        :ok

      {%{"from" => from, "to" => to}, _} ->
        if Enum.sort([from, to]) == Enum.sort([sender, data["to"]]),
          do: :ok,
          else: {:error, :invalid_reply}

      _other ->
        {:error, :invalid_reply}
    end
  end

  defp thread(_board, _sender, _data), do: :ok

  defp post(lead, board, sender, data, {audience, key}) do
    case board.keys[{sender, key}] do
      nil ->
        seq = board.revision + 1

        message =
          Map.merge(data, %{
            "from" => sender,
            "seq" => seq,
            "id" => "team:" <> ID.generate()
          })

        event = %{"message" => message, "audience" => audience, "key" => key}

        if size(message) <= @bytes - 2,
          do: commit(lead, board, event, message),
          else: {:error, :invalid_message}

      original ->
        if Map.drop(original, ~w(from seq id)) == data,
          do: {:ok, board, original},
          else: {:error, :key_conflict}
    end
  end

  @doc "Current subscriptions for an ordinary participant."
  @spec topics(board :: t(), member :: String.t()) :: [String.t()]
  def topics(board, member), do: Map.get(board.topics, member, @default_topics)

  defp subscribe(lead, board, sender, topic, action) do
    current = topics(board, sender)

    next =
      case action do
        "subscribe" -> Enum.sort(Enum.uniq([topic | current]))
        "unsubscribe" -> List.delete(current, topic)
      end

    reply = %{"topics" => next}

    cond do
      next == current -> {:ok, board, reply}
      length(next) > 16 -> {:error, :topic_limit}
      true -> commit(lead, board, Map.put(reply, "member", sender), reply)
    end
  end

  @doc "Most recent messages for human inspection, including direct conversations."
  @spec history(board :: t(), opts :: map()) :: [map()]
  def history(board, opts \\ %{}) do
    if Map.has_key?(opts, "after") do
      page(board.records, opts)["messages"]
    else
      board.records |> selected(opts) |> batch() |> Enum.reverse()
    end
  end

  defp selected(records, opts) do
    records
    |> Stream.map(&elem(&1, 0))
    |> Stream.filter(&matches?(&1, opts))
  end

  defp matches?(message, %{"member" => name}) when is_binary(name),
    do: name in [message["from"], message["to"]]

  defp matches?(message, %{"topic" => "@" <> name}),
    do: Map.has_key?(message, "to") and name in [message["from"], message["to"]]

  defp matches?(message, %{"topic" => topic}) when is_binary(topic), do: message["topic"] == topic
  defp matches?(_message, _opts), do: true

  defp visible?({message, _}, "board", _sender), do: Map.has_key?(message, "topic")
  defp visible?({message, _}, "outbox", sender), do: message["from"] == sender
  defp visible?({_message, audience}, "inbox", sender), do: sender in audience

  defp valid_page?(attrs) do
    index = Map.get(attrs, "after", 0)

    is_integer(index) and index >= 0 and
      (is_nil(attrs["topic"]) or Message.topic?(attrs["topic"]))
  end

  defp page(records, attrs) do
    after_seq = Map.get(attrs, "after", 0)

    eligible =
      records
      |> Stream.take_while(fn {message, _} -> message["seq"] > after_seq end)
      |> selected(attrs)
      |> Enum.reverse()

    messages = batch(eligible)
    next = if length(messages) < length(eligible), do: List.last(messages)["seq"]
    %{"messages" => messages, "next_after" => next}
  end

  @doc "Oldest unacknowledged deliveries, bounded by count and actual JSON bytes."
  @spec pending(board :: t(), member :: String.t()) :: [map()]
  def pending(board, member), do: board |> unread(member) |> batch()

  @doc "A direct question, handoff or answer can wake its recipient behind a page of posts."
  @spec directed?(board :: t(), member :: String.t()) :: boolean()
  def directed?(board, member) do
    Enum.any?(unread(board, member), fn
      %{"to" => ^member, "kind" => kind} = message ->
        kind in ~w(question handoff) or
          match?(
            {%{"kind" => "question", "from" => ^member}, _},
            board.index[message["reply_to"]]
          )

      _ ->
        false
    end)
  end

  defp unread(board, member) do
    board.queues
    |> Map.get(member, :queue.new())
    |> Stream.unfold(fn queue ->
      case :queue.out(queue) do
        {:empty, _} -> nil
        {{:value, message}, rest} -> {message, rest}
      end
    end)
  end

  defp batch(messages) do
    messages
    |> Stream.take(@page)
    |> Enum.reduce_while({[], 1}, fn message, {acc, n} ->
      bytes = n + size(message) + 1
      if bytes > @bytes, do: {:halt, {acc, n}}, else: {:cont, {[message | acc], bytes}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp size(message), do: byte_size(JSON.encode!(message))

  @doc "Last delivered board sequence for this member."
  @spec cursor(board :: t(), member :: String.t()) :: non_neg_integer()
  def cursor(board, member), do: Map.get(board.cursors, member, 0)

  @doc "Acknowledge a contiguous prefix, preserving unread messages on stale or partial receipts."
  @spec ack(lead :: pid(), board :: t(), member :: String.t(), ids :: [String.t()]) ::
          {:ok, t()} | {:error, term()}
  def ack(lead, board, member, ids) when is_list(ids) and length(ids) <= @page do
    fresh = Enum.drop_while(ids, &seen?(board, member, &1))
    expected = pending(board, member) |> Enum.take(length(fresh)) |> Enum.map(& &1["id"])

    cond do
      fresh == [] ->
        {:ok, board}

      fresh != expected ->
        {:error, :invalid_receipt}

      true ->
        {last, _} = board.index[List.last(fresh)]
        event = %{"member" => member, "through" => last["seq"]}
        with {:ok, updated, _} <- commit(lead, board, event, %{}), do: {:ok, updated}
    end
  end

  def ack(_lead, _board, _member, _ids), do: {:error, :invalid_receipt}

  defp seen?(board, member, id) do
    case board.index[id] do
      {message, audience} -> member in audience and message["seq"] <= cursor(board, member)
      nil -> false
    end
  end

  defp commit(lead, board, event, reply) do
    event = Map.merge(event, %{"lead_id" => board.lead_id, "team_id" => board.team_id})

    with true <- Session.id(lead) == board.lead_id,
         {:ok, %{revision: revision}} <-
           Session.put_document(lead, @namespace, board.revision, event) do
      {:ok, record(%{board | revision: revision}, event), reply}
    else
      false -> {:error, :wrong_lead}
      error -> error
    end
  end

  defp record(board, %{"message" => message, "audience" => names, "key" => key}) do
    item = {message, names}
    queues = Enum.reduce(names, board.queues, &enqueue(&2, &1, message))
    keys = if key, do: Map.put(board.keys, {message["from"], key}, message), else: board.keys

    %{
      board
      | records: [item | board.records],
        peer_messages: count_peer(board.peer_messages, message, "sent"),
        index: Map.put(board.index, message["id"], item),
        queues: queues,
        keys: keys
    }
  end

  defp record(board, %{"member" => name, "topics" => topics}),
    do: %{board | topics: Map.put(board.topics, name, topics)}

  defp record(board, %{"member" => name, "through" => seq}) do
    {queue, counts} =
      drop_through(Map.get(board.queues, name, :queue.new()), seq, board.peer_messages)

    %{
      board
      | cursors: Map.put(board.cursors, name, seq),
        peer_messages: counts,
        queues: Map.put(board.queues, name, queue)
    }
  end

  defp drop_through(queue, seq, counts) do
    case :queue.out(queue) do
      {{:value, %{"seq" => delivered} = message}, rest} when delivered <= seq ->
        drop_through(rest, seq, count_peer(counts, message, "delivered"))

      _other ->
        {queue, counts}
    end
  end

  defp count_peer(counts, %{"from" => from, "to" => to}, key)
       when from != "lead" and to != "lead",
       do: Map.update!(counts, key, &(&1 + 1))

  defp count_peer(counts, _, _), do: counts

  defp enqueue(queues, name, message) do
    queue = :queue.in(message, Map.get(queues, name, :queue.new()))
    Map.put(queues, name, queue)
  end
end
