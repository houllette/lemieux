defmodule Lemieux.Session.Recovery do
  @moduledoc false

  require Logger

  alias Lemieux.Clock
  alias Lemieux.Entry
  alias Lemieux.Input
  alias Lemieux.Options
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Session.Accounting
  alias Lemieux.Session.Catalog
  alias Lemieux.Session.Compacting
  alias Lemieux.Session.Core
  alias Lemieux.Session.Instrumentation
  alias Lemieux.Session.Prompts
  alias Lemieux.Session.Requests
  alias Lemieux.Session.Setup
  alias Lemieux.Session.State
  alias Lemieux.Session.ToolWave
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Turn

  @doc "Appends pending steers in arrival order before dispatch."
  @spec drain_steers(state :: State.t()) :: State.t()
  def drain_steers(%{reversed_steers: []} = state), do: state

  def drain_steers(state) do
    state.reversed_steers
    |> Enum.reverse()
    |> Enum.reduce(%{state | reversed_steers: []}, &append_steer/2)
  end

  @doc "Returns the queued steer texts in delivery order."
  @spec queued_steers(state :: State.t()) :: [String.t()]
  def queued_steers(state), do: state.reversed_steers |> Enum.reverse() |> Enum.map(&steer_text/1)

  @doc "Removes a queued steer by its identifier or matching text."
  @spec remove_steer(steers :: list(), selector :: {:id, String.t()} | String.t()) :: list()
  def remove_steer(steers, {:id, id}), do: List.keydelete(steers, id, 0)

  def remove_steer(steers, text) do
    found = Enum.find(steers, &(steer_text(&1) == text))
    List.delete(steers, found)
  end

  defp steer_text({_id, text}), do: text
  defp steer_text(text), do: text

  defp append_steer({id, text}, state), do: append_steer(state, text, id: id)
  defp append_steer(text, state), do: append_steer(state, text, [])

  defp append_steer(state, text, opts) do
    state
    |> Input.begin(:queued_steer, text)
    # A steer carries no attestation or composition metadata. It may guide
    # the running task but cannot supply a new original source.
    |> Core.append(
      {:user, %{"text" => text}, nil},
      Keyword.put(opts, :meta, %{"authored_ranges" => []})
    )
  end

  @doc "Discards queued steers and records the affected identifiers."
  @spec discard_steers(state :: State.t()) :: State.t()
  def discard_steers(state) do
    case Enum.flat_map(state.reversed_steers, fn
           {id, _text} -> [id]
           _text -> []
         end) do
      [] -> %{state | reversed_steers: []}
      ids -> Core.emit(%{state | reversed_steers: []}, {:steers_discarded, ids})
    end
  end

  # An external owner can be the only work keeping a session busy. In
  # that case there is no lead turn whose completion can drain the queue.
  # Cancellation already removed the registration and discarded its queue.
  @doc "Releases the matching owner and resumes queued work only on a transition to idle."
  @spec release_work_owner(
          state :: State.t(),
          id :: String.t(),
          owner :: pid(),
          follow_ups :: :drain | :defer
        ) :: State.t()
  def release_work_owner(state, id, owner, follow_ups) do
    if state.subagent_groups[id] == owner do
      released = %{state | subagent_groups: Map.delete(state.subagent_groups, id)}

      release_queue(released, follow_ups)
    else
      state
    end
  end

  # The host can detach while the lead is itself waiting on a stop
  # hook. Releasing the last owner lets that turn finish. Defer its
  # usual drain too, leaving input visible to the host until shutdown.
  defp release_queue(state, :defer),
    do: %{state | defer_follow_ups?: state.reversed_follow_ups != [] and Core.busy?(state)}

  defp release_queue(state, :drain),
    do: if(Core.busy?(state), do: state, else: maybe_follow_up(state))

  @doc "Starts the next queued follow-up when one is available."
  @spec maybe_follow_up(state :: State.t()) :: State.t()
  def maybe_follow_up(%{defer_follow_ups?: true} = state), do: %{state | defer_follow_ups?: false}
  def maybe_follow_up(%{reversed_follow_ups: []} = state), do: state

  def maybe_follow_up(state) do
    [text | rest] = Enum.reverse(state.reversed_follow_ups)

    state
    |> Map.put(:reversed_follow_ups, Enum.reverse(rest))
    |> Prompts.start_follow_up_hook(text)
  end

  @doc "Advances the turn and applies the resulting effects in order."
  @spec fold(state :: State.t(), event :: term()) :: State.t()
  def fold(state, event) do
    {turn, effects} = Turn.step(state.turn, event)

    Enum.reduce(effects, %{state | turn: turn}, &ToolWave.apply_effect(&2, &1))
  end

  # The provider stopped without a terminal event. Nothing else will arrive,
  # so the turn is closed here or the session stays busy forever — which is
  # the failure that looks like a hung agent rather than a failed one.
  @doc "Closes a provider turn even if the stream ended without a terminal event."
  @spec close(state :: State.t(), result :: term()) :: State.t()
  def close(%{turn: nil} = state, _result), do: state

  def close(%{compaction: %{context_recovery_reason: reason}} = state, _result)
      when not is_nil(reason) do
    begin_context_recovery(state, reason)
  end

  # The failed task returning after its error was already answered with a
  # retry: there is nothing left to close.
  def close(%{provider_retry: %{}} = state, _result), do: state

  def close(state, {:error, reason}), do: provider_failure(state, reason, :closed)
  def close(state, result), do: fold(state, {:error, close_reason(result)})

  @doc "Accounts for a failed provider attempt and decides how to recover."
  @spec provider_failure(state :: State.t(), reason :: term(), phase :: :stream | :closed) ::
          State.t()
  def provider_failure(state, reason, phase) do
    state = state |> Catalog.learn_window(reason) |> Accounting.account_missing_usage()

    cond do
      recoverable_context_error?(state, reason) ->
        state = Core.put_compaction(state, :context_recovery_attempted?, true)
        # A stream error can precede task exit. Wait for close/2 before starting compaction.
        if phase == :stream,
          do: Core.put_compaction(state, :context_recovery_reason, reason),
          else: begin_context_recovery(state, reason)

      retryable_now?(state, reason) ->
        begin_provider_retry(state, reason)

      true ->
        fold(state, {:error, stop_error(state, reason)})
    end
  end

  defp close_reason(:ok), do: :incomplete_stream
  defp close_reason(other), do: {:unexpected_provider_return, other}

  @doc "Checks whether a context overflow can be retried after compaction."
  @spec recoverable_context_error?(state :: State.t(), reason :: term()) :: boolean()
  def recoverable_context_error?(state, reason) do
    state.compaction.auto_compaction? and ProviderError.context_limit?(reason) and
      not state.compaction.context_recovery_attempted? and
      not state.provider_progress? and not Turn.progressed?(state.turn) and compactable?(state)
  end

  defp compactable?(state) do
    case Compacting.compaction_plan(
           state,
           Compacting.sendable(state, Core.behavior_entries(state), Requests.request_opts(state))
         ) do
      {:ok, _plan} -> true
      :nothing_to_do -> false
    end
  end

  defp begin_context_recovery(state, reason) do
    state = if state.turn.usage, do: checkpoint_partial(state), else: state

    state =
      state
      |> Instrumentation.finish_turn_telemetry(:error)
      |> Map.put(:turn_ref, nil)
      |> Accounting.account_missing_usage()
      |> Core.put_compaction(:context_recovery_reason, reason)
      |> Core.emit({:context_recovery, %{action: :compact_and_retry, reason: reason}})

    case Compacting.start_compacting(state, nil, reason) do
      nil ->
        state
        |> Core.put_compaction(:context_recovery_reason, nil)
        |> fold({:error, reason})

      compacting ->
        compacting
    end
  end

  # -- provider retries -------------------------------------------------------

  # A request is sent again when the failure is one the provider may not repeat,
  # the account is not what failed, and the attempts are not used up. Generous,
  # because a gateway once answered a request with a compile error page and an
  # afternoon's tool results ended behind it — and because a person may not be
  # there: `lmx run` in CI has nobody to type `/retry`.
  #
  # A request that had already produced output is retried too. It used to end
  # the turn, on the reasoning that the model might have acted on the half it
  # produced — but nothing it produced has run: tool calls only run once a
  # response is complete (`{:done, _}`), so a partial answer is words and
  # unannounced calls, and nothing in the workspace depends on them. What was
  # said is kept on the transcript as a partial entry for the person who
  # watched it arrive, and the request is answered afresh.
  #
  # The two progress signals are redundant on purpose. `start_turn/1` clears
  # both together and every event that sets one sets the other, so either alone
  # would do — which is exactly why neither should be tidied away. A retry that
  # resent a partial answer as though it were finished is the failure with no
  # evidence in the transcript, so it gets two locks.
  @doc "Checks the active retry policy against this failure and attempt."
  @spec retryable_now?(state :: State.t(), reason :: term()) :: boolean()
  def retryable_now?(%{provider_retry_policy: nil}, _reason), do: false

  def retryable_now?(state, reason) do
    # Quota, billing and authentication failures. Waiting does not refill an
    # account or fix a key, and an exhausted OpenAI quota arrives as a 429
    # that the rate-limit rule would otherwise wait out six times before
    # saying so.
    (not progressed?(state) or state.provider_retry_policy.after_output) and
      state.retry_attempt < state.provider_retry_policy.max_attempts and
      not ProviderError.account?(reason) and
      not delay_exceeds_policy?(state.provider_retry_policy, reason) and
      ProviderError.transient?(reason, state.provider_retry_policy.classify) and
      retry_admitted?(state)
  end

  @doc "Marks a transient error as deferred when its delay exceeds policy."
  @spec stop_error(state :: State.t(), reason :: term()) :: term()
  def stop_error(%{provider_retry_policy: policy}, reason) do
    if delay_exceeds_policy?(policy, reason) and not ProviderError.account?(reason) and
         ProviderError.transient?(reason, policy.classify),
       do: ProviderError.defer_retry(reason),
       else: reason
  end

  defp delay_exceeds_policy?(nil, _reason), do: false

  defp delay_exceeds_policy?(policy, reason) do
    case ProviderError.retry_after_ms(reason) do
      delay when is_integer(delay) -> delay > policy.max_delay_ms
      nil -> false
    end
  end

  defp progressed?(state), do: state.provider_progress? or Turn.progressed?(state.turn)

  # Budgets count actual attempts, including retries. Ixway's one-request
  # sessions used to wait out Retry-After only to replace the provider error
  # with an inevitable budget stop. Check before scheduling, including the
  # unknown spend a failed attempt without usage leaves behind. Dispatch still
  # checks the freshly prepared request, since hooks may change its estimate.
  defp retry_admitted?(state) do
    request = state.evidence.current_run.pending_request

    state.turns_taken < state.max_turns and
      Accounting.request_budget(state, request) == :ok
  end

  @doc "Schedules the provider retry and preserves any interrupted output."
  @spec begin_provider_retry(state :: State.t(), reason :: term()) :: State.t()
  def begin_provider_retry(state, reason) do
    after_output? = progressed?(state)
    state = checkpoint_partial(state)
    attempt = state.retry_attempt + 1
    delay = retry_delay(state.provider_retry_policy, reason, attempt)
    ref = make_ref()
    timer = Clock.send_after(state.clock, self(), {:provider_retry, ref}, delay)
    category = ProviderError.category(reason)

    Logger.warning(
      "lemieux: provider request failed (#{category}); retrying in #{delay}ms " <>
        "(attempt #{attempt} of #{state.provider_retry_policy.max_attempts}): " <>
        ProviderError.message(reason)
    )

    state
    |> Instrumentation.finish_turn_telemetry(:error)
    |> Map.merge(%{
      # The dead task's late events must not reach a turn that is over, and
      # the turn stays so the session reads as busy through the backoff.
      turn_ref: nil,
      provider_retry: %{
        ref: ref,
        timer: timer,
        attempt: attempt,
        delay_ms: delay,
        reason: reason,
        category: category,
        request_id: state.current_request_id
      }
    })
    |> Core.emit(
      {:provider_retry,
       %{
         attempt: attempt,
         max: state.provider_retry_policy.max_attempts,
         delay_ms: delay,
         category: category,
         reason: reason,
         after_output: after_output?
       }}
    )
  end

  # What the model had said when the stream died, written as a record and
  # marked partial so no request sends it again, under the id its deltas were
  # streamed with so a screen can close what it drew. The turn that follows
  # is a fresh one: were the retry refused later, the error would fold into a
  # turn with nothing left to write twice.
  defp checkpoint_partial(%{turn: %Turn{} = turn} = state) do
    state =
      case Turn.checkpoint(turn) do
        nil ->
          state

        {:assistant, payload, usage} ->
          ToolWave.apply_effect(
            state,
            {:append, {:assistant, Turn.partial_payload(payload), usage}}
          )
      end

    %{state | turn: Turn.new(Lemieux.ID.generate()), provider_progress?: false}
  end

  defp checkpoint_partial(state), do: state

  # Honor a provider delay hint up to the cap. Otherwise the six default retries
  # wait 2, 4, 8, 16, 32 and 60 seconds, enough for a brief outage to clear
  # without making a transient blip expensive.
  defp retry_delay(policy, reason, attempt) do
    (ProviderError.retry_after_ms(reason) ||
       policy.base_delay_ms * Integer.pow(2, attempt - 1))
    |> min(policy.max_delay_ms)
    |> max(0)
  end

  @doc "Builds the retry details exposed to subscribers."
  @spec retry_note(retry :: map()) :: map()
  def retry_note(retry) do
    %{
      "attempt" => retry.attempt,
      "after_request_id" => retry.request_id,
      "category" => Atom.to_string(retry.category),
      "reason" => ProviderError.message(retry.reason),
      "delay_ms" => retry.delay_ms
    }
  end

  @doc "Validates and normalizes retry options or disables automatic retries."
  @spec retry_policy(opts :: false | keyword()) :: map() | nil
  def retry_policy(false), do: nil

  def retry_policy(opts) when is_list(opts) do
    %{
      max_attempts: Options.positive!(opts, :max_attempts, 6),
      base_delay_ms: Options.positive!(opts, :base_delay_ms, 2_000),
      max_delay_ms: Options.positive!(opts, :max_delay_ms, :timer.minutes(1)),
      after_output: Setup.boolean_option(opts, :after_output, true),
      classify: classifier_option(opts)
    }
  end

  def retry_policy(other),
    do:
      raise(
        ArgumentError,
        "provider_retry must be a keyword list or false, got: #{inspect(other)}"
      )

  defp classifier_option(opts) do
    case Keyword.get(opts, :classify) do
      nil ->
        nil

      classify when is_function(classify, 1) ->
        classify

      other ->
        raise ArgumentError,
              "provider_retry :classify must be a one-argument function, got: #{inspect(other)}"
    end
  end

  # Admission is `{module, ref}` so a host may swap the algorithm and not only
  # the process. A bare pid or name is the older shape and means the shipped
  # limiter; `nil` disables admission.
  @doc "Resolves the provider admission module and handle for this runtime."
  @spec admission_option(opts :: keyword(), supervisor :: atom()) :: {module(), term()} | nil
  def admission_option(opts, supervisor) do
    case Keyword.get(opts, :provider_limiter, :default) do
      :default -> Sup.provider_admission(supervisor)
      nil -> nil
      {module, ref} when is_atom(module) -> {module, ref}
      ref when is_pid(ref) or is_atom(ref) -> {Lemieux.ProviderLimiter, ref}
    end
  end

  # The last thing the conversation did was fail on the provider's side.
  # A turn budget or a cancellation also ends in an entry, but not one that
  # sending the request again would change.
  @doc "Checks whether the last recorded stop permits a manual provider retry."
  @spec retryable_stop?(state :: State.t()) :: boolean()
  def retryable_stop?(state) do
    case Enum.find(
           state.reversed_entries,
           &(&1.type in [:user, :assistant, :tool_result, :error, :cancelled])
         ) do
      %Entry{type: :error, payload: %{"category" => _category}} -> true
      _other -> false
    end
  end
end
