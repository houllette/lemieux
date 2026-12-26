defmodule Lemieux.Session.Compacting do
  @moduledoc false

  require Logger

  alias Lemieux.Clock
  alias Lemieux.Compaction
  alias Lemieux.Context
  alias Lemieux.Contract
  alias Lemieux.Provider
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot
  alias Lemieux.Session.Accounting
  alias Lemieux.Session.Audit
  alias Lemieux.Session.Compacting.Planning
  alias Lemieux.Session.Compacting.Summary
  alias Lemieux.Session.Core
  alias Lemieux.Session.Instrumentation
  alias Lemieux.Session.Recovery
  alias Lemieux.Session.Requests
  alias Lemieux.Session.State
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Telemetry
  alias Lemieux.Usage

  @summary_retry_delay_ms 2_000

  # The prepared request, including host hook changes, is the only truthful
  # input to an admission decision. Compaction still runs between turns.
  @doc "Continues the current turn through request preparation."
  @spec continue(state :: State.t()) :: State.t()
  def continue(state), do: Requests.start_turn(state)

  @doc "Chooses the automatic compaction trigger, respecting backoff and preflight state."
  @spec due?(
          state :: State.t(),
          request :: Request.t(),
          measurement :: Request.measurement() | nil
        ) :: false | :length_limited | {:threshold | :price | :advice, map()}
  def due?(state, request, measurement), do: Planning.due?(state, request, measurement)

  @doc "Stops the session when the prepared request cannot fit the context window."
  @spec stop_at_context_limit(state :: map()) :: map()
  def stop_at_context_limit(state), do: Planning.stop_at_context_limit(state)

  @doc "Checks that compaction advice has a supported shape and bounds."
  @spec valid_compaction_advice?(advice :: term()) :: boolean()
  def valid_compaction_advice?(advice), do: Planning.valid_compaction_advice?(advice)

  @doc "Discards advice that no longer applies to this request."
  @spec prune_advice(state :: State.t(), request :: Request.t()) :: State.t()
  def prune_advice(state, request), do: Planning.prune_advice(state, request)

  @doc "Checks whether the previous automatic summary freed enough room for this request."
  @spec verify_room(
          state :: State.t(),
          request :: Request.t(),
          measurement :: Request.measurement() | nil
        ) :: State.t()
  def verify_room(state, request, measurement),
    do: Planning.verify_room(state, request, measurement)

  @doc "Computes the session's current position in its context window."
  @spec context(state :: State.t()) :: Context.t()
  def context(state), do: Planning.context(state)

  @doc "Computes context position and delegated usage entries in one pass."
  @spec context_with_delegated(state :: State.t()) :: {Context.t(), [map()]}
  def context_with_delegated(state), do: Planning.context_with_delegated(state)

  @doc "Asks the selected strategy to split history into a summary and retained tail."
  @spec compaction_plan(state :: State.t(), entries :: [Lemieux.Entry.t()], opts :: keyword()) ::
          {:ok, Compaction.plan()} | :nothing_to_do
  def compaction_plan(state, entries, opts \\ []),
    do: Planning.compaction_plan(state, entries, opts)

  @doc "Renders the current system prompt and sendable history through the active projection."
  @spec render(state :: map(), entries :: [Lemieux.Entry.t()], opts :: keyword()) ::
          {String.t() | nil, [Lemieux.Entry.t()], map()}
  def render(state, entries, opts), do: Planning.render(state, entries, opts)

  @doc "Returns the entries that remain visible to the provider after compaction."
  @spec sendable(state :: State.t(), entries :: [Lemieux.Entry.t()], opts :: keyword()) :: [
          Lemieux.Entry.t()
        ]
  def sendable(state, entries, opts \\ []), do: Planning.sendable(state, entries, opts)

  @doc "Combines the latest summary with the current system prompt."
  @spec with_summary(state :: State.t(), entries :: [Lemieux.Entry.t()]) :: String.t() | nil
  def with_summary(state, entries), do: Planning.with_summary(state, entries)

  @doc "Cuts the visible conversation through the newest transcript entry."
  @spec clear_context(state :: State.t()) ::
          {:reply, {:ok, map()} | {:error, :nothing_to_do}, State.t()}
  def clear_context(state), do: Planning.clear_context(state)

  @doc "Builds the tool-free model request that summarises `plan.elder`."
  @spec summary_request(state :: State.t(), plan :: map()) :: Request.t()
  def summary_request(state, plan) do
    system = Planning.instructions(state, Planning.previous_summary(state, plan))
    Summary.request(state, plan, system)
  end

  @doc "Runs the summary request through the provider and collects its events."
  @spec summarise(
          provider :: Provider.t(),
          route :: map(),
          request :: Request.t(),
          provider_metadata :: map()
        ) :: tuple()
  def summarise(provider, route, request, provider_metadata),
    do: Summary.summarise(provider, route, request, provider_metadata)

  @doc "Finds the latest usage event, defaulting to an empty map when absent."
  @spec summary_usage(events :: list()) :: map()
  def summary_usage(events), do: Summary.usage(events)

  @doc "Formats a compaction failure for display."
  @spec describe(reason :: term()) :: String.t()
  def describe(reason), do: Summary.describe(reason)

  # Returns the state with a summarising task running, or `nil` when there is
  # nothing worth cutting — which lets `continue/1` fall through to the turn
  # rather than having two ways to say "carry on".
  @doc "Starts a summary, returning nil when an automatic attempt has nothing to summarize."
  @spec start_compacting(state :: State.t(), from :: GenServer.from() | nil) ::
          State.t() | {:noreply, State.t()} | nil
  def start_compacting(state, from), do: start_compacting(state, from, nil)

  @doc "Starts a summary while retaining any provider error that triggered recovery."
  @spec start_compacting(
          state :: State.t(),
          from :: GenServer.from() | nil,
          recovery_reason :: term()
        ) :: State.t() | {:noreply, State.t()} | nil
  def start_compacting(state, from, recovery_reason) do
    case take_planned(state, from, recovery_reason) do
      {plan, state} when is_map(plan) ->
        start_compaction(state, plan, from, recovery_reason)

      {nil, state} ->
        sendable =
          Planning.sendable(state, Core.behavior_entries(state), Requests.request_opts(state))

        case Planning.compaction_plan(state, sendable) do
          {:ok, plan} -> start_compaction(state, plan, from, recovery_reason)
          :nothing_to_do -> nothing_to_compact(state, from)
        end
    end
  end

  defp take_planned(%{compaction: %{forecast: %{__plan__: plan} = forecast}} = state, nil, nil) do
    {plan, Core.put_compaction(state, :forecast, Map.delete(forecast, :__plan__))}
  end

  defp take_planned(state, _from, _recovery_reason), do: {nil, state}

  defp nothing_to_compact(_state, nil), do: nil

  defp nothing_to_compact(state, from) do
    GenServer.reply(from, {:error, :nothing_to_do})

    {:noreply, state}
  end

  defp start_compaction(state, plan, from, recovery_reason, retry \\ nil) do
    case prepare_plan(state, plan) do
      {:ok, checked} ->
        state
        |> summary_request(checked)
        |> Summary.retry_request(state, retry)
        |> dispatch_summary(state, checked, from, recovery_reason, retry)

      :stale ->
        if from, do: GenServer.reply(from, {:error, :stale_compaction})
        state = Core.put_compaction(state, :last_failure, :other)
        if from, do: {:noreply, state}, else: after_compaction({state, from, recovery_reason})
    end
  end

  # Backoff retains a cut, not a lease on its original contents. Reuse the
  # boundaries without replanning over the request and failure entries
  # appended in the meantime.
  defp prepare_plan(state, plan) do
    {module, _} = state.compaction.strategy

    if function_exported?(module, :prepare_summary, 2) do
      entries = Core.behavior_entries(state)
      {_, cstate} = Planning.projection(state, entries, :summarization)

      with {:ok, elder, provenance} <- module.prepare_summary(cstate, plan.elder),
           true <- Enum.map(elder, & &1.id) == Enum.map(plan.elder, & &1.id),
           true <- is_map(provenance) and byte_size(JSON.encode!(provenance)) <= 65_536 do
        {:ok,
         Map.merge(plan, %{
           elder: elder,
           provenance: provenance,
           previous_summary: module.summary(cstate, entries)
         })}
      else
        _ -> :stale
      end
    else
      {:ok, plan}
    end
  end

  defp dispatch_summary(request, state, plan, from, recovery_reason, retry) do
    state = state |> Core.put_compaction(:advice, nil) |> Audit.prepare_harness_snapshot(request)

    case Accounting.reserve_request(state, request) do
      {:ok, state} ->
        provider = state.provider

        state =
          if state.compaction.forecast do
            Core.emit(
              state,
              {:compaction_planned,
               %{trigger: state.compaction.trigger, forecast: state.compaction.forecast}}
            )
          else
            state
          end

        request_snapshot =
          RequestSnapshot.build(request, Audit.request_snapshot_opts(state, kind: :compaction))

        state = Core.append(state, {:request, request_snapshot, nil})
        request_id = RequestSnapshot.id(request_snapshot)

        compaction_started_at =
          Telemetry.start(
            [:compaction],
            Instrumentation.telemetry_metadata(state, %{
              request_id: request_id,
              kind: Instrumentation.recovery_kind(recovery_reason)
            })
          )

        provider_metadata =
          Instrumentation.telemetry_metadata(state, %{request_id: request_id, kind: :compaction})

        route = Requests.provider_route(state, request_snapshot)

        task =
          Task.Supervisor.async(Sup.task_supervisor(state.supervisor), fn ->
            Requests.run_compaction_provider(
              route,
              provider,
              request,
              provider_metadata,
              request_id
            )
          end)

        compacting = %{
          task: task,
          plan: plan,
          from: from,
          request_id: request_id,
          recovery_reason: recovery_reason,
          trigger: state.compaction.trigger || compaction_trigger(from, recovery_reason),
          forecast: state.compaction.forecast,
          started_at: compaction_started_at,
          retry_strategy: retry,
          diagnostics: Summary.diagnostics(state, request, route.input_bytes),
          retry: nil
        }

        state =
          state
          |> Core.put_compaction(:trigger, nil)
          |> Core.put_compaction(:forecast, nil)
          |> Core.put_compaction(:compacting, compacting)
          |> Map.put(:request_cost_pending?, true)

        if from, do: {:noreply, state}, else: state

      {:error, payload} when is_nil(from) ->
        Accounting.budget_stop(state, payload)

      {:error, payload} ->
        GenServer.reply(from, {:error, {:budget, payload}})
        {:noreply, state}
    end
  end

  defp compaction_trigger(from, _recovery_reason) when not is_nil(from), do: :manual
  defp compaction_trigger(_from, recovery_reason) when not is_nil(recovery_reason), do: :overflow
  defp compaction_trigger(_from, _recovery_reason), do: :threshold

  # A summary waiting out its retry has no task and no running telemetry: its
  # failed attempt was accounted when it failed.
  @doc "Cancels the summary task or its pending retry and replies to any waiting caller."
  @spec cancel_compacting(state :: State.t(), compacting :: map() | nil) :: :ok
  def cancel_compacting(_state, nil), do: :ok

  def cancel_compacting(state, %{task: nil, retry: %{timer: timer}} = compacting) do
    Clock.cancel(state.clock, timer)
    reply_compacting_cancelled(compacting)
  end

  def cancel_compacting(state, compacting) do
    Telemetry.stop(
      [:compaction],
      compacting.started_at,
      Instrumentation.telemetry_metadata(state, %{
        request_id: compacting.request_id,
        kind: Instrumentation.recovery_kind(compacting.recovery_reason),
        outcome: :cancelled
      })
    )

    Task.shutdown(compacting.task, 0)
    reply_compacting_cancelled(compacting)
  end

  @doc "Cancels an outstanding MCP grace timer when present."
  @spec cancel_mcp_wait(state :: State.t(), wait :: map() | nil) :: :ok
  def cancel_mcp_wait(state, %{timer: timer}) when is_reference(timer),
    do: Clock.cancel(state.clock, timer)

  def cancel_mcp_wait(_state, _wait), do: :ok

  defp reply_compacting_cancelled(%{from: nil}), do: :ok
  defp reply_compacting_cancelled(%{from: from}), do: GenServer.reply(from, {:error, :cancelled})

  @doc "Retries an eligible failed summary or settles the completed compaction."
  @spec finish_compacting(state :: State.t(), result :: tuple()) :: State.t()
  def finish_compacting(state, result) do
    case summary_retry(state, result) do
      {:retry, state} -> state
      :no_retry -> state |> compaction_finished(result) |> after_compaction()
    end
  end

  # Both recovery paths share one retry. Length exhaustion gets a different
  # writing target and smaller input over the same safe cut, within the
  # original output cap.
  defp summary_retry(
         %{
           provider_retry_policy: policy,
           compaction: %{compacting: %{retry_strategy: nil} = compacting}
         } = state,
         {_outcome, _events} = result
       )
       when is_map(policy) do
    reason = Summary.failure(result)

    cond do
      # As in ordinary turn recovery, a 429 can mean a depleted account.
      not is_nil(reason) and not ProviderError.account?(reason) and
          ProviderError.transient?(reason, policy.classify) ->
        delay =
          min(ProviderError.retry_after_ms(reason) || @summary_retry_delay_ms, :timer.minutes(1))

        {:retry, schedule_summary_retry(state, compacting, result, :transient, delay)}

      is_nil(reason) and is_nil(compacting.from) and Summary.finish_reason(result) == "length" ->
        {:retry, schedule_summary_retry(state, compacting, result, :shorter_summary, 0)}

      true ->
        :no_retry
    end
  end

  defp summary_retry(_state, _result), do: :no_retry

  defp schedule_summary_retry(state, compacting, result, strategy, delay) do
    request_id = compacting.request_id

    Logger.warning(
      "lemieux: summarising session #{state.id} failed; retrying in #{delay}ms (#{strategy})"
    )

    payload = Summary.failure_payload(compacting, result, Atom.to_string(strategy))

    state =
      state
      |> emit_compaction_metadata(result, request_id)
      |> Accounting.account_compaction(result)
      |> Core.append(
        {:error, Map.put(payload, "retrying", true),
         Summary.error_usage(state, result, request_id)}
      )

    Telemetry.stop(
      [:compaction],
      compacting.started_at,
      Instrumentation.telemetry_metadata(state, %{
        request_id: request_id,
        kind: Instrumentation.recovery_kind(compacting.recovery_reason),
        outcome: :error
      })
    )

    ref = make_ref()
    timer = Clock.send_after(state.clock, self(), {:compaction_retry, ref}, delay)

    Core.put_compaction(state, :compacting, %{
      compacting
      | task: nil,
        retry: %{ref: ref, timer: timer, strategy: strategy}
    })
  end

  @doc "Restarts a delayed summary request after its backoff period."
  @spec resume_compaction(state :: State.t(), compacting :: map()) :: State.t()
  def resume_compaction(state, compacting) do
    state =
      state
      |> Core.put_compaction(:trigger, compacting.trigger)
      |> Core.put_compaction(:forecast, compacting.forecast)

    case start_compaction(
           state,
           compacting.plan,
           compacting.from,
           compacting.recovery_reason,
           compacting.retry.strategy
         ) do
      {:noreply, state} -> state
      state -> state
    end
  end

  @doc "Settles the summary task and returns the waiting caller and recovery context."
  @spec compaction_finished(state :: State.t(), result :: tuple()) ::
          {State.t(), GenServer.from() | nil, term()}
  def compaction_finished(state, result) do
    %{
      plan: plan,
      from: from,
      request_id: request_id,
      recovery_reason: recovery_reason,
      trigger: trigger,
      started_at: started_at
    } = compacting = state.compaction.compacting

    state =
      state
      |> emit_compaction_metadata(result, request_id)
      |> Core.put_compaction(:compacting, nil)
      |> Accounting.account_compaction(result)

    state =
      with {:ok, summary, usage} <- Summary.outcome(state, result),
           {:ok, ^plan} <- prepare_plan(state, plan),
           {:ok, state} <- compacted(state, plan, summary, usage, from, request_id, trigger) do
        state
      else
        {:error, reason} -> compaction_failed(state, reason, result, compacting)
        _changed -> compaction_failed(state, "summary inputs changed", result, compacting)
      end

    Telemetry.stop(
      [:compaction],
      started_at,
      Instrumentation.telemetry_metadata(state, %{
        request_id: request_id,
        kind: Instrumentation.recovery_kind(recovery_reason),
        outcome: if(state.compaction.last_failure, do: :error, else: :ok)
      })
    )

    {state, from, recovery_reason}
  end

  defp emit_compaction_metadata(state, {:crashed, _reason}, _request_id), do: state

  defp emit_compaction_metadata(state, {_outcome, events}, request_id) do
    Enum.reduce(events, state, fn
      {:response_metadata, metadata}, state ->
        Core.emit(state, {:response_metadata, Map.put(metadata, :request_id, request_id)})

      _event, state ->
        state
    end)
  end

  # An explicit `compact/2` leaves the session idle: whoever asked for it was
  # not waiting for a turn. A threshold compaction is standing in front of one,
  # so the turn goes ahead.
  @doc "Resumes the pending turn or returns control to the manual caller."
  @spec after_compaction(outcome :: {State.t(), GenServer.from() | nil, term()}) :: State.t()
  def after_compaction({state, nil, nil}), do: Requests.start_turn(state)

  def after_compaction({%{compaction: %{last_failure: failure}} = state, nil, recovery_reason})
      when not is_nil(failure) do
    state
    |> Core.put_compaction(:context_recovery_reason, nil)
    |> Recovery.fold({:error, recovery_reason})
  end

  def after_compaction({state, nil, _recovery_reason}) do
    state
    |> Core.put_compaction(:context_recovery_reason, nil)
    |> Requests.start_turn()
  end

  def after_compaction({state, _from, _recovery_reason}), do: state

  defp compacted(
         state,
         %{elder: [first | _rest] = elder} = plan,
         summary,
         provider_usage,
         from,
         request_id,
         trigger
       ) do
    last = List.last(elder)

    if durable_entry?(state, first.id) and durable_entry?(state, last.id) do
      {:ok, persist_compaction(state, plan, summary, provider_usage, from, request_id, trigger)}
    else
      {:error, "compaction plan boundary does not exist in transcript"}
    end
  end

  defp compacted(_state, _plan, _summary, _provider_usage, _from, _request_id, _trigger),
    do: {:error, "compaction plan has no entries to summarise"}

  defp durable_entry?(state, id) when is_binary(id),
    do: Enum.any?(state.reversed_entries, &(&1.id == id))

  defp durable_entry?(_state, _id), do: false

  defp persist_compaction(state, plan, summary, provider_usage, from, request_id, trigger) do
    # Read back only when asked for: a summary nobody asked to structure
    # that happens to contain a `Decisions` heading is prose.
    sections = if state.compaction.summary_sections, do: Planning.sections(state, summary)

    # Measured here because it is the last moment it can be: appending the entry
    # below makes the position unmeasured until the next response. An entry count
    # says how much transcript went; the reason to compact is the window.
    tokens = Context.compacted(Planning.context(state), Core.entries(state), plan.elder, summary)

    payload = %{
      "summary" => summary,
      "from" => plan.elder |> List.first() |> Map.fetch!(:id),
      "to" => plan.elder |> List.last() |> Map.fetch!(:id),
      "entries" => length(plan.elder),
      "request_id" => request_id,
      "trigger" => Atom.to_string(trigger),
      "sections" =>
        sections && Map.new(sections, fn {key, items} -> {Atom.to_string(key), items} end)
    }

    usage =
      provider_usage
      |> Usage.normalize(state.compaction.summary_model || state.model)
      |> Map.put("request_id", request_id)

    state =
      state
      |> Core.forget_compaction_failures()
      # Only one the loop started itself is checked: a request follows it
      # at once. After an explicit `compact/2` the session goes idle.
      |> Core.put_compaction(:verify_room?, is_nil(from))
      |> Core.append({:compaction, with_provenance(payload, plan), usage})
      |> Core.emit(
        {:compacted,
         %{
           summary: summary,
           entries: Enum.map(plan.elder, & &1.id),
           sections: sections,
           tokens: tokens,
           usage: usage,
           trigger: trigger
         }}
      )

    if from, do: GenServer.reply(from, {:ok, %{summary: summary, entries: length(plan.elder)}})

    state
  end

  defp with_provenance(payload, %{provenance: provenance}) do
    bound = Map.put(payload, "provenance", provenance)
    Map.put(bound, "provenance_sha256", Contract.digest(bound))
  end

  defp with_provenance(payload, _plan), do: payload

  # The conversation is untouched, which is the whole point: a summariser that
  # failed must not cost anybody their history. The turn goes ahead with the
  # full conversation, and will usually work — the threshold fires well before
  # the window is actually full.
  defp compaction_failed(state, reason, result, compacting) do
    Logger.warning("lemieux: could not summarise session #{state.id}: #{reason}")

    usage = Summary.error_usage(state, result, compacting.request_id)
    recovery = if compacting.retry_strategy, do: "exhausted", else: "unavailable"
    failure = if Summary.finish_reason(result) == "length", do: :length, else: :other

    state =
      Core.append(state, {:error, Summary.failure_payload(compacting, result, recovery), usage})

    state =
      state
      |> Core.put_compaction(:last_failure, failure)
      |> Core.back_off_compaction()
      |> Core.emit({:compaction_failed, reason})

    if compacting.from, do: GenServer.reply(compacting.from, {:error, reason})

    if failure == :length do
      # The provider's overflow path otherwise immediately repeats the same
      # cut on the same prompt, despite the summary already using its retry.
      Core.put_compaction(state, :context_recovery_attempted?, true)
    else
      state
    end
  end
end
