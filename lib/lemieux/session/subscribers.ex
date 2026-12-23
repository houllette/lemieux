defmodule Lemieux.Session.Subscribers do
  @moduledoc false

  @max_transient_queue 1_000

  defstruct pids: MapSet.new(), refs: %{}, waiters: %{}

  @typep delivery :: :result | :events
  @type t :: %__MODULE__{
          pids: MapSet.t(pid()),
          refs: %{optional(pid()) => reference()},
          waiters: %{optional(reference()) => {reference(), delivery()}}
        }

  @doc "Checks whether the session has any active subscriber monitors."
  @spec empty?(subscribers :: t()) :: boolean()
  def empty?(subscribers),
    do: map_size(subscribers.refs) == 0 and map_size(subscribers.waiters) == 0

  # Awaiters use a private alias, even when the same process is already
  # subscribed to this session. Monitor its owner in case it dies without
  # reaching Await's cleanup clause.
  @doc "Registers a wait owned by a monitored process."
  @spec watch(subscribers :: t(), owner :: pid(), waiter :: nil | {reference(), delivery()}) ::
          t()
  def watch(subscribers, _owner, nil), do: subscribers

  def watch(subscribers, owner, {tag, mode}) do
    monitor = Process.monitor(owner, tag: {:waiter_down, tag})
    put_in(subscribers.waiters[tag], {monitor, mode})
  end

  @doc "Removes the waiter identified by its unique tag."
  @spec unwatch(subscribers :: t(), tag :: reference()) :: t()
  def unwatch(subscribers, tag) do
    case Map.pop(subscribers.waiters, tag) do
      {nil, _waiters} ->
        subscribers

      {{monitor, _mode}, waiters} ->
        Process.demonitor(monitor, [:flush])
        %{subscribers | waiters: waiters}
    end
  end

  @doc "Creates a monitored subscriber set from the initial recipients."
  @spec new(pid() | [pid()] | nil) :: t()
  def new(subscriber) do
    pids = normalize(subscriber)
    %__MODULE__{pids: pids, refs: Map.new(pids, &{&1, Process.monitor(&1)})}
  end

  @doc "Adds a subscriber once and monitors its lifetime."
  @spec add(t(), pid()) :: t()
  def add(%__MODULE__{pids: pids} = subscribers, pid) when is_pid(pid) do
    if MapSet.member?(pids, pid) do
      subscribers
    else
      %{
        subscribers
        | pids: MapSet.put(pids, pid),
          refs: Map.put(subscribers.refs, pid, Process.monitor(pid))
      }
    end
  end

  @doc "Removes the subscriber and releases its monitor."
  @spec remove(t(), pid()) :: t()
  def remove(%__MODULE__{} = subscribers, pid) when is_pid(pid) do
    case Map.pop(subscribers.refs, pid) do
      {nil, _refs} ->
        subscribers

      {ref, refs} ->
        Process.demonitor(ref, [:flush])
        %{subscribers | pids: MapSet.delete(subscribers.pids, pid), refs: refs}
    end
  end

  @doc "Handles a matching subscriber exit and rejects unrelated monitors."
  @spec down(t(), reference(), pid()) :: {:ok, t()} | :error
  def down(%__MODULE__{} = subscribers, ref, pid) do
    case Map.get(subscribers.refs, pid) do
      ^ref ->
        {:ok,
         %{
           subscribers
           | pids: MapSet.delete(subscribers.pids, pid),
             refs: Map.delete(subscribers.refs, pid)
         }}

      _other ->
        :error
    end
  end

  @doc "Delivers the session event to subscribers and matching waiters."
  @spec broadcast(t(), String.t(), term()) :: :ok
  def broadcast(%__MODULE__{pids: pids, refs: refs, waiters: waiters}, session_id, event) do
    if map_size(refs) > 0, do: Enum.each(pids, &deliver(&1, session_id, event))
    notify(waiters, session_id, event)
  end

  defp notify(waiters, _id, _event) when map_size(waiters) == 0, do: :ok

  defp notify(waiters, id, event) do
    result? = match?({kind, _} when kind in [:entry, :error, :finished], event)

    :maps.foreach(
      fn tag, {_ref, mode} ->
        if result? or mode == :events, do: send(tag, {tag, id, event})
      end,
      waiters
    )
  end

  defp deliver(subscriber, session_id, {kind, _payload} = event)
       when kind in [:text_delta, :thinking_delta, :tool_delta, :tool_call_delta] do
    case Process.info(subscriber, :message_queue_len) do
      {:message_queue_len, length} when length < @max_transient_queue ->
        send(subscriber, {:lemieux, session_id, event})

      _slow_or_dead ->
        :ok
    end
  end

  defp deliver(subscriber, session_id, event),
    do: send(subscriber, {:lemieux, session_id, event})

  defp normalize(nil), do: MapSet.new()
  defp normalize(subscriber) when is_pid(subscriber), do: MapSet.new([subscriber])

  defp normalize(subscribers) when is_list(subscribers) do
    if Enum.all?(subscribers, &is_pid/1) do
      MapSet.new(subscribers)
    else
      invalid_subscriber!()
    end
  end

  defp normalize(_subscriber), do: invalid_subscriber!()

  defp invalid_subscriber! do
    raise ArgumentError, ":subscriber must be a pid, a list of pids, or nil"
  end
end
