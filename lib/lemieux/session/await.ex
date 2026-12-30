defmodule Lemieux.Session.Await do
  @moduledoc """
  Prompting a session and waiting for the work to finish.

  What `Lemieux.Session.await/3` and `Lemieux.run/2` are built on. A session
  answers a prompt by streaming events to its subscribers, which is the right
  shape for a screen and the wrong one for a job that wants an answer: every
  embedder was writing the same receive loop, and the ones that subscribed
  their own process kept receiving that session's events long after they had
  stopped caring.

  Prompt admission and the private subscription are one session call. A
  separate subscribe call could collect the end of a competing prompt.
  The session sends results directly to a fresh process alias. Revoking it
  cuts off delivery even if the session is busy when the caller returns.
  A permanent subscription by the same caller is independent of this one.
  """

  alias Lemieux.Background.Completion
  alias Lemieux.Entry
  alias Lemieux.OpenTelemetry
  alias Lemieux.Session
  alias Lemieux.Usage

  @typedoc "What one prompt produced; see `Lemieux.Session.await/3`."
  @type result :: %{
          session_id: String.t(),
          text: String.t(),
          stop_reason: term(),
          error: term() | nil,
          usage: Usage.t(),
          entries: [Entry.t()]
        }

  @doc """
  Prompts `session` and waits for `{:finished, _}`. See `Lemieux.Session.await/3`.

  The session is monitored for the whole wait. One that goes down before it
  finishes — or was already gone — answers `{:error, {:session_down, reason}}`
  with its exit reason, instead of a wait that never ends: nothing else would
  ever send the `:finished` the loop is waiting for.
  """
  @spec run(session :: Session.session(), text :: String.t(), opts :: keyword()) ::
          {:ok, result()} | {:error, {:session_down, term()} | :timeout | term()}
  def run(session, text, opts), do: run(session, text, opts, nil)

  @doc false
  @spec run(
          session :: Session.session(),
          text :: String.t(),
          opts :: keyword(),
          deadline_at :: integer() | nil
        ) :: {:ok, result()} | {:error, term()}
  def run(session, text, opts, deadline_at) when is_binary(text) and is_list(opts) do
    await(session, text, opts, deadline_at)
  end

  @doc "Retries the last provider failure with the same private subscription as a prompt."
  @spec retry(session :: Session.session(), opts :: keyword()) ::
          {:ok, result()} | {:error, term()}
  def retry(session, opts), do: await(session, :retry, opts, nil)

  defp await(session, text, opts, deadline_at) do
    case GenServer.whereis(session) do
      pid when is_pid(pid) -> watch(pid, text, opts, deadline_at)
      _gone -> {:error, {:session_down, :noproc}}
    end
  end

  defp watch(session, text, opts, deadline_at) do
    monitor = Process.monitor(session)
    tag = :erlang.alias()
    timeout = Keyword.get(opts, :timeout, :infinity)
    on_event = Keyword.get(opts, :on_event)
    background? = Keyword.get(opts, :background, false) == true
    # An inactivity timeout resets on *every* event. Background cancellation
    # also needs the session id as soon as the first event arrives.
    delivery =
      if is_nil(on_event) and timeout == :infinity and not background?, do: :result, else: :events

    try do
      request = submission(text, opts, {tag, delivery})

      with :ok <- before_deadline(deadline_at, &GenServer.call(session, request, &1)) do
        collect(tag, monitor, %{
          deadline_at: deadline_at,
          timeout: timeout,
          on_event: on_event,
          entries: [],
          error: nil,
          id: nil,
          session: session,
          background?: background?
        })
      end
    after
      Process.demonitor(monitor, [:flush])
      :erlang.unalias(tag)
      GenServer.cast(session, {:end_wait, tag})
      flush(tag)
    end
  end

  defp submission(:retry, _opts, waiter), do: {:retry, waiter}

  defp submission(text, opts, waiter) do
    input = Keyword.take(opts, [:attestation, :authored_ranges, :literal])
    {:prompt, text, OpenTelemetry.capture_contexts(), input, waiter}
  end

  defp before_deadline(deadline_at, fun) do
    case remaining(deadline_at) do
      0 -> {:error, :deadline_exceeded}
      timeout -> call(fn -> fun.(timeout) end, deadline_at)
    end
  end

  # A session that died between the lookup and a call answers the call with
  # an exit. That is the same fact the monitor reports during the wait, so it
  # gets the same answer rather than taking the caller down with it.
  defp call(fun, deadline_at) do
    fun.()
  catch
    :exit, {:timeout, {GenServer, :call, _args}} when not is_nil(deadline_at) ->
      if remaining(deadline_at) == 0,
        do: {:error, :deadline_exceeded},
        else: {:error, {:session_down, :timeout}}

    :exit, {reason, {GenServer, :call, _args}} ->
      {:error, {:session_down, reason}}
  end

  defp flush(tag) do
    receive do
      {^tag, _id, _event} -> flush(tag)
    after
      0 -> :ok
    end
  end

  defp collect(tag, monitor, acc) do
    case remaining(acc.deadline_at) do
      0 -> {:error, :deadline_exceeded}
      remaining -> receive_event(tag, monitor, acc, remaining)
    end
  end

  defp receive_event(tag, monitor, acc, remaining) do
    receive do
      {^tag, id, event} ->
        notify(acc.on_event, event)

        if remaining(acc.deadline_at) == 0 do
          {:error, :deadline_exceeded}
        else
          advance(tag, monitor, note(%{acc | id: id}, event), event)
        end

      {:DOWN, ^monitor, :process, _pid, reason} ->
        {:error, {:session_down, reason}}

      {:background_cancelled, id} when id == acc.id and acc.background? ->
        {:ok, result(acc, :cancelled)}
    after
      min(acc.timeout, remaining) ->
        if remaining(acc.deadline_at) == 0,
          do: {:error, :deadline_exceeded},
          else: {:error, :timeout}
    end
  end

  defp advance(tag, monitor, %{background?: true} = acc, {:finished, :stop}) do
    case Completion.settle(acc.session) do
      :waiting -> collect(tag, monitor, acc)
      :done -> {:ok, result(acc, :stop)}
    end
  end

  defp advance(_tag, _monitor, acc, {:finished, reason}), do: {:ok, result(acc, reason)}
  defp advance(tag, monitor, acc, _event), do: collect(tag, monitor, acc)

  defp remaining(nil), do: :infinity
  defp remaining(deadline_at), do: max(deadline_at - System.monotonic_time(:millisecond), 0)

  defp notify(nil, _event), do: :ok
  defp notify(fun, event) when is_function(fun, 1), do: fun.(event)

  defp note(acc, {:entry, %Entry{} = entry}), do: %{acc | entries: [entry | acc.entries]}
  defp note(acc, {:error, reason}), do: %{acc | error: reason}
  defp note(acc, _event), do: acc

  defp result(acc, stop_reason) do
    entries = Enum.reverse(acc.entries)

    %{
      session_id: acc.id,
      text: answer(acc.entries),
      stop_reason: stop_reason,
      error: acc.error,
      usage: entries |> Enum.map(& &1.usage) |> Enum.filter(&is_map/1) |> Usage.sum(),
      entries: entries
    }
  end

  # The last answer the model gave, not the last text anywhere: a partial
  # answer kept from a retried request is a record, and the answer is what
  # the retry said.
  defp answer(entries) do
    entries
    |> Enum.find(&(&1.type == :assistant and &1.payload["partial"] != true))
    |> text()
  end

  defp text(%Entry{payload: %{"content" => content}}) when is_list(content),
    do: Entry.content_text(content)

  defp text(_entry), do: ""
end
