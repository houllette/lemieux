defmodule Lemieux.Session.Compacting do
  @moduledoc false

  require Logger

  alias Lemieux.Clock
  alias Lemieux.Compaction
  alias Lemieux.Compaction.Price
  alias Lemieux.Context
  alias Lemieux.Context.Forecast
  alias Lemieux.Contract
  alias Lemieux.Messages
  alias Lemieux.Provider
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot
  alias Lemieux.Session.Accounting
  alias Lemieux.Session.Audit
  alias Lemieux.Session.Catalog
  alias Lemieux.Session.Core
  alias Lemieux.Session.Instrumentation
  alias Lemieux.Session.Recovery
  alias Lemieux.Session.Requests
  alias Lemieux.Session.State
  alias Lemieux.Session.ToolWave
  alias Lemieux.Session.Window
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Telemetry
  alias Lemieux.Tool
  alias Lemieux.Usage

  # A summary's output budget. It was 4,096, which a reasoning model at high
  # effort spent entirely on reasoning, so the summary stopped at its length
  # limit and compaction turned itself off. The summarising request now asks
  # for low effort as well; the cap only bounds an explicit host maximum.
  @summary_max_tokens 8_192
  @summary_max_tokens_cap 16_384
  @summary_retry_delay_ms 2_000
  @summary_retry_tool_bytes 2_048

  # The prepared request, including host hook changes, is the only truthful
  # input to an admission decision. Compaction still runs between turns.
  @doc "Continues the current turn through request preparation."
  @spec continue(state :: State.t()) :: State.t()
  def continue(state), do: Requests.start_turn(state)

  @doc "Chooses the automatic compaction trigger, respecting backoff and preflight state."
  @spec due?(
          state :: State.t(),
          request :: Lemieux.Request.t(),
          measurement :: Lemieux.Request.measurement() | nil
        ) :: false | :length_limited | {:threshold | :price | :advice, map()}
  def due?(%{compaction: %{auto_compaction?: false}}, _request, _measurement), do: false
  # After a failed summary the threshold waits out a backoff counted in
  # requests. It used to stop for the rest of the session, so one gateway
  # hiccup during a summary left a long session to run into the provider's
  # own limit with nothing standing in the way.
  def due?(%{compaction: %{retry_at: at}, request_count: count} = state, request, measurement)
      when is_integer(at) and count < at,
      do: if(length_limited?(state, request, measurement), do: :length_limited, else: false)

  def due?(%{compaction: %{preflight_attempted?: true}}, _request, _measurement), do: false

  def due?(state, request, measurement) do
    forecast = forecast(state, request, measurement)

    cond do
      threshold_due?(state, forecast.input_tokens) ->
        {:threshold, %{input_tokens: forecast.input_tokens, source: forecast.source}}

      decision = price_due?(state, request, forecast.input_tokens, measurement) ->
        decision

      advice_due?(state, request) ->
        {:advice, state.compaction.advice}

      true ->
        false
    end
  end

  # The forecast belongs to the prepared turn. During backoff, recheck it
  # for each prompt because its input and the host's request hooks can change.
  defp length_limited?(
         %{compaction: %{last_failure: :length}, context_window: window} = state,
         request,
         measurement
       )
       when is_integer(window),
       do: forecast(state, request, measurement).input_tokens >= window

  defp length_limited?(_state, _request, _measurement), do: false

  @doc "Stops the session when the prepared request cannot fit the context window."
  @spec stop_at_context_limit(state :: map()) :: map()
  def stop_at_context_limit(state) do
    state
    |> Core.put_compaction(:preflight_attempted?, false)
    |> ToolWave.stop(
      :compaction_failed,
      "The summary hit its length limit and the next request is forecast to exceed the " <>
        "context window. The transcript is intact. Use /compact after selecting a model " <>
        "with a larger window, or resume with a different summary model."
    )
  end

  @doc "Checks that compaction advice has a supported shape and bounds."
  @spec valid_compaction_advice?(advice :: term()) :: boolean()
  def valid_compaction_advice?(
        %{
          model: model,
          reason: reason,
          expires_at: %DateTime{} = expires_at
        } = advice
      )
      when is_binary(model) and reason in [:cost, :logical] do
    target = Map.get(advice, :keep_recent_tokens)
    scope = Map.get(advice, :scope)

    DateTime.compare(expires_at, DateTime.utc_now()) == :gt and
      (is_nil(target) or (is_integer(target) and target > 0)) and
      (is_nil(scope) or (is_binary(scope) and scope != ""))
  end

  def valid_compaction_advice?(_advice), do: false

  defp advice_due?(%{compaction: %{advice: advice}}, request) when is_map(advice) do
    advice.model == request.model and
      DateTime.compare(advice.expires_at, DateTime.utc_now()) == :gt and
      (is_nil(Map.get(advice, :scope)) or
         Map.get(request.context, "compaction_scope") == advice.scope)
  end

  defp advice_due?(_state, _request), do: false

  @doc "Discards advice that no longer applies to this request."
  @spec prune_advice(state :: State.t(), request :: Lemieux.Request.t()) :: State.t()
  def prune_advice(%{compaction: %{advice: advice}} = state, request) when is_map(advice) do
    if advice_due?(state, request),
      do: state,
      else: Core.put_compaction(state, :advice, nil)
  end

  def prune_advice(state, _request), do: state

  defp forecast(state, request, measurement),
    do:
      Forecast.input(request, {:newest_first, state.reversed_entries},
        measurement: measurement,
        counter: state.compaction.input_token_counter
      )

  # A session whose own instructions and tools forecast past the threshold
  # cannot be brought under it by summarising the conversation, so it is not
  # tried: on a 4,096-token window lmx's system prompt and nine tools are
  # already over 0.8 of it, and it summarised every third request until a
  # request budget stopped the run with no answer. The person is told about
  # a window that small once (`Lemieux.Session.Window`).
  defp threshold_due?(state, tokens) do
    case threshold(state) do
      nil -> false
      threshold -> tokens >= threshold and Window.overhead(state) < threshold
    end
  end

  defp threshold(%{compaction: %{compact_at: at}} = state) when is_number(at) do
    case effective_window(state) do
      nil -> nil
      window -> window * at
    end
  end

  defp threshold(_state), do: nil

  # Set by an automatic compaction, settled by the request built after it. If
  # that request is still over the threshold the summary made no room, and
  # summarising again would make none either; the threshold backs off and
  # the session says so, rather than paying for a summary every few requests
  # on a window its own instructions nearly fill. Measured on a 4,096-token
  # window: two summaries in eight requests and no answer.
  @doc "Checks whether the previous automatic summary freed enough room for this request."
  @spec verify_room(
          state :: State.t(),
          request :: Lemieux.Request.t(),
          measurement :: Lemieux.Request.measurement() | nil
        ) :: State.t()
  def verify_room(%{compaction: %{verify_room?: true}} = state, request, measurement) do
    state = Core.put_compaction(state, :verify_room?, false)
    tokens = forecast(state, request, measurement).input_tokens

    case threshold(state) do
      threshold when is_number(threshold) and tokens >= threshold ->
        state = Core.back_off_ineffective_compaction(state)

        Core.emit(
          state,
          {:compaction_ineffective,
           %{
             input_tokens: tokens,
             threshold: round(threshold),
             window: effective_window(state),
             retry_in: state.compaction.retry_at - state.request_count
           }}
        )

      _room ->
        state
    end
  end

  def verify_room(state, _request, _measurement), do: state

  defp price_due?(state, request, before, measurement) do
    prices = prices_for(state, request)

    Price.above_first_band?(prices, request.model, before) and
      price_plan(state, request, before, prices, measurement)
  end

  # Resolve after request hooks. A model change, transport override or a
  # premium service tier can invalidate a rate from the previous turn.
  defp prices_for(%{compaction: %{price_tiers: :auto}} = state, request) do
    case Provider.compaction_price_tiers(state.provider, request) do
      [] -> %{}
      bands -> %{request.model => bands}
    end
  end

  defp prices_for(state, _request), do: state.compaction.price_tiers || %{}

  defp price_plan(state, request, before, prices, measurement) do
    sendable = sendable(state, Core.behavior_entries(state), Requests.request_opts(state))

    # A different summary model needs its own rates. Two requests for
    # the same model must agree, since the curve is keyed by model.
    with {:ok, plan} <- compaction_plan(state, sendable),
         summary = summary_request(state, plan),
         model = summary.model,
         %{^model => bands} <- prices_for(state, summary),
         ^bands <- Map.get(prices, model, bands) do
      prices = Map.put(prices, model, bands)

      summary_input =
        Forecast.input(summary, [], counter: state.compaction.input_token_counter).input_tokens

      summary_output = Keyword.fetch!(summary.params, :max_tokens)

      # The pending request may include prompts added by a hook. Dropping
      # everything except plan.tail can falsely put it in a cheaper band.
      elder = MapSet.new(plan.elder, & &1.id)
      kept = Enum.reject(request.entries, &MapSet.member?(elder, &1.id))
      after_bytes = Request.input_bytes(%{request | entries: kept})

      after_tokens =
        round(before * after_bytes / Request.input_bytes(request, measurement)) + summary_output

      opts = [
        model: request.model,
        summary_model: summary.model,
        expected_output_tokens: state.compaction.price_expected_output_tokens,
        cached_input_tokens:
          Forecast.reusable_tokens(request, {:newest_first, state.reversed_entries}),
        minimum_savings_usd: state.compaction.price_minimum_savings_usd
      ]

      case Price.evaluate(
             before,
             after_tokens,
             summary_input,
             summary_output,
             prices,
             opts
           ) do
        {:compact, economics} -> {:price, economics}
        :continue -> false
      end
    else
      _unpriced_or_no_plan -> false
    end
  end

  @doc "Computes the session's current position in its context window."
  @spec context(state :: State.t()) :: Lemieux.Context.t()
  def context(state) do
    Context.position(Core.entries(state),
      window: Window.known(state),
      planning_window: Window.planning(state),
      compact_at: if(state.compaction.auto_compaction?, do: state.compaction.compact_at),
      price_compaction?:
        state.compaction.auto_compaction? and
          map_size(prices_for(state, %Request{model: state.model, params: state.params})) > 0
    )
  end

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
    sendable = sendable(state, Core.behavior_entries(state), Requests.request_opts(state))

    case compaction_plan(state, sendable) do
      {:ok, plan} -> start_compaction(state, plan, from, recovery_reason)
      :nothing_to_do -> nothing_to_compact(state, from)
    end
  end

  # -- the compaction seam ----------------------------------------------------
  #
  # Every call the loop makes into compaction goes through these, so a host's
  # `:compaction` module sees all of them and the shipped default sees the same
  # ones. What stays above and below is the trigger: *when* to summarise is the
  # loop's, because only it knows it is between turns.

  @doc "Asks the selected strategy to split history into a summary and retained tail."
  @spec compaction_plan(state :: State.t(), entries :: [Lemieux.Entry.t()]) ::
          {:ok, Lemieux.Compaction.plan()} | :nothing_to_do
  def compaction_plan(state, entries) do
    {module, cstate} = state.compaction.strategy
    module.plan(cstate, entries, plan_opts(state))
  end

  # `:keep` travels only when a host set it, so its default lives in one
  # place — `Lemieux.Compaction.plan/2` — and a replacement chooses its own.
  #
  # The capped window travels always, as information: with nothing else set,
  # the shipped plan turns it into a token target. The count-based rule that
  # was the only default could cut only at a later `:user` entry, so one
  # prompt followed by a long run of tool calls — the session somebody leaves
  # to fix a test suite — could not be compacted at all, and ended when the
  # provider refused it.
  defp plan_opts(state) do
    target =
      case {state.compaction.advice, state.compaction.keep_recent_tokens, state.compaction.keep,
            state.compaction.price_tiers} do
        {%{keep_recent_tokens: value}, _configured, _keep, _prices} when is_integer(value) ->
          value

        {_advice, nil, nil, prices} when map_size(prices) > 0 ->
          20_000

        {_advice, value, _keep, _prices} ->
          value
      end

    [keep: state.compaction.keep, keep_recent_tokens: target, window: effective_window(state)]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  # The window compaction plans against: the model's own, or the fallback when
  # nobody knows it, and never more than the cap. Only the trigger and the
  # retained tail use this; a status line still reports the model's real window.
  defp effective_window(state), do: Window.planning(state)

  defp projection(state, entries, purpose \\ :request) do
    {module, cstate} = state.compaction.strategy

    if function_exported?(module, :snapshot, 3) do
      context = %{
        session_id: state.id,
        through: state.next_seq - 1,
        purpose: purpose,
        model: state.compaction.summary_model || state.model
      }

      {module, module.snapshot(cstate, entries, context)}
    else
      {module, cstate}
    end
  end

  # A host can rotate the data a strategy sees. Render the summary and tail
  # against one view so a request cannot contain halves of two projections.
  @doc "Renders the current system prompt and sendable history through the active projection."
  @spec render(state :: map(), entries :: [Lemieux.Entry.t()], opts :: keyword()) ::
          {String.t() | nil, [Lemieux.Entry.t()], map()}
  def render(state, entries, opts) do
    {module, cstate} = projection(state, entries)
    summary = module.summary(cstate, entries)
    system = module.with_summary(cstate, state.system, summary)

    audit =
      if function_exported?(module, :snapshot, 3),
        do: %{summary_supplied?: is_binary(summary)},
        else: %{}

    {system, module.applied(cstate, entries, opts), audit}
  end

  @doc "Returns the entries that remain visible to the provider after compaction."
  @spec sendable(state :: State.t(), entries :: [Lemieux.Entry.t()], opts :: keyword()) :: [
          Lemieux.Entry.t()
        ]
  def sendable(state, entries, opts \\ []) do
    {module, cstate} = projection(state, entries)
    module.applied(cstate, entries, opts)
  end

  defp conversation?(state, entries) do
    {module, cstate} = state.compaction.strategy
    module.conversation?(cstate, entries)
  end

  defp compaction_sections(state, summary) do
    {module, cstate} = state.compaction.strategy
    module.sections(cstate, summary)
  end

  defp compaction_instructions(state, previous) do
    {module, cstate} = state.compaction.strategy
    module.instructions(cstate, previous, sections: state.compaction.summary_sections)
  end

  @doc "Combines the latest summary with the current system prompt."
  @spec with_summary(state :: State.t(), entries :: [Lemieux.Entry.t()]) :: String.t() | nil
  def with_summary(state, entries) do
    {module, cstate} = projection(state, entries)
    module.with_summary(cstate, state.system, module.summary(cstate, entries))
  end

  # The cut point is the newest entry on the transcript rather than the newest
  # *sendable* one, so the compaction this writes also supersedes any earlier
  # one — otherwise clearing twice would leave the first summary in the system
  # prompt and the session would not be clear at all.
  @doc "Cuts the visible conversation through the newest transcript entry."
  @spec clear_context(state :: State.t()) ::
          {:reply, {:ok, map()} | {:error, :nothing_to_do}, State.t()}
  def clear_context(state) do
    entries = Core.behavior_entries(state)

    if conversation?(state, entries) do
      {:reply, {:ok, %{entries: length(sendable(state, entries))}}, cut(state, entries)}
    else
      {:reply, {:error, :nothing_to_do}, state}
    end
  end

  defp cut(state, entries) do
    sendable = sendable(state, entries)

    payload = %{
      "summary" => nil,
      "from" => sendable |> List.first() |> Map.fetch!(:id),
      "to" => entries |> List.last() |> Map.fetch!(:id),
      "entries" => length(sendable),
      "request_id" => nil
    }

    state
    |> Core.forget_compaction_failures()
    |> Core.append({:compaction, payload, nil})
    |> Core.emit({:cleared, %{entries: length(sendable)}})
    # A cut makes the position unmeasured — `Lemieux.Context` says why — and that is
    # exactly what a status line exists to show. Without this, clearing said it had
    # cleared the conversation while the footer went on reporting the window it had
    # just emptied.
    |> then(&Core.emit(&1, {:context, context(&1)}))
  end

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
        |> summary_retry_request(state, retry)
        |> dispatch_summary(state, checked, from, recovery_reason, retry)

      :stale ->
        if from, do: GenServer.reply(from, {:error, :stale_compaction})
        state = Core.put_compaction(state, :last_failure, :other)
        if from, do: {:noreply, state}, else: after_compaction({state, from, recovery_reason})
    end
  end

  # Backoff retains a cut, not a lease on its original contents. Reuse the
  # boundaries, including synthetic continuation entries, without replanning
  # over the request and failure entries appended in the meantime.
  defp prepare_plan(state, plan) do
    {module, _} = state.compaction.strategy

    if function_exported?(module, :prepare_summary, 2) do
      entries = Core.behavior_entries(state)
      {_, cstate} = projection(state, entries, :summarization)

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

  defp previous_summary(_state, %{previous_summary: previous}), do: previous

  defp previous_summary(state, _plan) do
    entries = Core.behavior_entries(state)
    {module, cstate} = projection(state, entries, :summarization)
    module.summary(cstate, entries)
  end

  defp summary_request(state, plan) do
    %Request{
      model: state.compaction.summary_model || state.model,
      system: compaction_instructions(state, previous_summary(state, plan)),
      entries: Compaction.summarising(plan.elder),
      # No tools: the summariser is writing, not working, and a tool call in
      # the middle of it would be a call nobody is going to run.
      tools: [],
      params: summary_params(state),
      context: %{single_use: true},
      output_schema: nil
    }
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
          diagnostics: summary_diagnostics(state, request, route.input_bytes),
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

  defp summary_retry_request(request, state, :shorter_summary) do
    target = request.params[:max_tokens] |> div(3) |> max(1) |> min(1_500)

    %{
      request
      | params: summary_retry_params(request, state),
        entries: Enum.map(request.entries, &trim_summary_result/1),
        system:
          request.system <>
            "\n\nFinish within #{target} tokens. Prioritize the user's " <>
            "constraints, completed work and next steps. Condense older details and keep any required headings."
    }
  end

  defp summary_retry_request(request, _state, _retry), do: request

  defp summary_retry_params(request, state) do
    explicit = state.compaction.summary_params
    efforts = Provider.reasoning_efforts(state.provider, request.model)

    with false <- Keyword.has_key?(explicit, :reasoning_effort),
         effort when is_binary(effort) <- Enum.find(~w(none minimal low), &(&1 in efforts)) do
      Keyword.put(request.params, :reasoning_effort, effort)
    else
      _unchanged -> request.params
    end
  end

  # Keep the safe cut and tool call/result identities. The retry only clips
  # reproducible lookup output in its own request, retaining both ends for
  # evidence such as the file path and the final matching lines.
  defp trim_summary_result(%{type: :tool_result, payload: payload} = entry) do
    case payload do
      %{"name" => name, "output" => output, "error" => false}
      when name in ~w(read glob grep) and is_binary(output) and
             byte_size(output) > @summary_retry_tool_bytes ->
        %{
          entry
          | payload: %{payload | "output" => Tool.truncate(output, @summary_retry_tool_bytes)}
        }

      _other ->
        entry
    end
  end

  defp trim_summary_result(entry), do: entry

  defp summary_diagnostics(state, request, input_bytes) do
    {strategy, _config} = state.compaction.strategy
    effort = request.params[:reasoning_effort]

    %{
      "strategy" => inspect(strategy),
      "model" => request.model,
      "input_bytes" => input_bytes,
      "input_tokens_estimate" => div(input_bytes + 3, 4),
      "forecast_tokens" => (state.compaction.forecast || %{})[:input_tokens],
      "max_tokens" => request.params[:max_tokens],
      "reasoning_effort" => if(effort in ~w(none minimal low medium high xhigh max), do: effort)
    }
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
    reason = summary_failure(result)

    cond do
      # As in ordinary turn recovery, a 429 can mean a depleted account.
      not is_nil(reason) and not ProviderError.account?(reason) and
          ProviderError.transient?(reason, policy.classify) ->
        delay =
          min(ProviderError.retry_after_ms(reason) || @summary_retry_delay_ms, :timer.minutes(1))

        {:retry, schedule_summary_retry(state, compacting, result, :transient, delay)}

      is_nil(reason) and is_nil(compacting.from) and summary_finish_reason(result) == "length" ->
        {:retry, schedule_summary_retry(state, compacting, result, :shorter_summary, 0)}

      true ->
        :no_retry
    end
  end

  defp summary_retry(_state, _result), do: :no_retry

  defp summary_failure({:crashed, _reason}), do: nil

  defp summary_failure({outcome, events}) do
    case {emitted_error(events), outcome} do
      {nil, {:error, reason}} -> reason
      {reason, _outcome} -> reason
    end
  end

  defp schedule_summary_retry(state, compacting, result, strategy, delay) do
    request_id = compacting.request_id

    Logger.warning(
      "lemieux: summarising session #{state.id} failed; retrying in #{delay}ms (#{strategy})"
    )

    payload = failure_payload(compacting, result, Atom.to_string(strategy))

    state =
      state
      |> emit_compaction_metadata(result, request_id)
      |> Accounting.account_compaction(result)
      |> Core.append(
        {:error, Map.put(payload, "retrying", true),
         summary_error_usage(state, result, request_id)}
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

  # A summary is writing, not reasoning, and it has a budget. It used to inherit
  # the session's effort with a 4,096-token cap, which a reasoning model at high
  # effort spent on thinking before it wrote a word; the request stopped at its
  # length limit, and that one failure turned compaction off for the session.
  # Low effort where the model offers it, and a larger budget, unless the host
  # said otherwise in `:summary_params`.
  defp summary_params(state) do
    explicit = state.compaction.summary_params
    model = state.compaction.summary_model || state.model

    state.params
    |> Keyword.merge(explicit)
    |> summary_access(state, model)
    |> summary_effort(explicit, Provider.reasoning_efforts(state.provider, model))
    |> Keyword.put(:max_tokens, summary_max_tokens(state.params, explicit))
    |> Catalog.compatible_priority_params(state.provider, model)
  end

  defp summary_access(params, state, "openai:" <> _id) do
    if state.params[:standard_access] == true,
      do: Keyword.put(params, :standard_access, true),
      else: params
  end

  defp summary_access(params, _state, _model), do: Keyword.delete(params, :standard_access)

  defp summary_effort(params, explicit, efforts) do
    cond do
      Keyword.has_key?(explicit, :reasoning_effort) -> params
      "low" in efforts -> Keyword.put(params, :reasoning_effort, "low")
      "minimal" in efforts -> Keyword.put(params, :reasoning_effort, "minimal")
      true -> params
    end
  end

  defp summary_max_tokens(params, explicit) do
    case {Keyword.get(explicit, :max_tokens), Keyword.get(params, :max_tokens)} do
      {count, _session} when is_integer(count) and count > 0 ->
        count

      {_summary, count} when is_integer(count) and count > 0 ->
        min(count, @summary_max_tokens_cap)

      _unset ->
        @summary_max_tokens
    end
  end

  # Run inside the task, so the events arrive in this process's own mailbox and
  # can be drained in order once the request is over. An accumulator would need
  # somewhere mutable to live; the mailbox already is that, and messages a
  # process sends itself keep their order.
  @doc "Runs the summary request through the provider and collects its events."
  @spec summarise(
          provider :: Provider.t(),
          route :: map(),
          request :: Request.t(),
          provider_metadata :: map()
        ) :: tuple()
  def summarise(provider, route, request, provider_metadata) do
    me = self()

    outcome =
      Accounting.run_provider(
        provider,
        route,
        request,
        provider_metadata,
        fn event ->
          send(me, {:summary_event, event})
        end
      )

    {outcome, drain_summary([])}
  end

  defp drain_summary(events) do
    receive do
      {:summary_event, event} -> drain_summary([event | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  # The assembled message wins over the deltas for the same reason it does in
  # `Lemieux.Turn`: it is what the provider actually produced.
  defp summary_text(events) do
    case Enum.find(events, &match?({:message, _payload}, &1)) do
      {:message, payload} ->
        text_of(payload)

      nil ->
        events |> Enum.filter(&match?({:text_delta, _text}, &1)) |> Enum.map_join(&elem(&1, 1))
    end
  end

  defp text_of(%{"content" => content}) when is_list(content) do
    content
    |> Enum.filter(&(Map.get(&1, "type") == "text"))
    |> Enum.map_join(&Map.get(&1, "text", ""))
  end

  defp text_of(_payload), do: ""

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
      with {:ok, summary, usage} <- summary_outcome(state, result),
           {:ok, ^plan} <- prepare_plan(state, plan) do
        compacted(state, plan, summary, usage, from, request_id, trigger)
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

  # A summarising request can fail three ways and all three land here: the
  # provider returned an error, it emitted one as its last event, or the task
  # running it died. An empty answer counts too — a compaction entry with no
  # summary in it would cut the conversation and replace it with nothing.
  defp summary_outcome(_state, {:crashed, reason}), do: {:error, describe(reason)}

  defp summary_outcome(state, {outcome, events}) do
    case {emitted_error(events), outcome} do
      {nil, :ok} ->
        with :ok <- complete_summary(events),
             {:ok, text} <- text_or_nothing(state, summary_text(events)),
             :ok <- summary_size(state, text) do
          {:ok, text, summary_usage(events)}
        end

      {nil, {:error, reason}} ->
        {:error, describe(reason)}

      {reason, _outcome} ->
        {:error, describe(reason)}
    end
  end

  defp complete_summary(events) do
    case List.last(events) do
      {:done, :stop} ->
        if Enum.any?(events, &match?({:tool_call, _}, &1)),
          do: {:error, "summariser attempted a tool call"},
          else: :ok

      {:done, reason} ->
        {:error, "summariser stopped with #{inspect(reason)}"}

      _other ->
        {:error, "summariser did not finish"}
    end
  end

  defp summary_size(state, text) do
    if byte_size(text) <= state.compaction.summary_max_bytes,
      do: :ok,
      else: {:error, "summariser exceeded summary_max_bytes"}
  end

  @doc "Finds the latest usage event, defaulting to an empty map when absent."
  @spec summary_usage(events :: list()) :: map()
  def summary_usage(events) do
    Enum.find_value(Enum.reverse(events), %{}, fn
      {:usage, usage} when is_map(usage) -> usage
      _event -> nil
    end)
  end

  defp emitted_error(events) do
    Enum.find_value(events, fn
      {:error, reason} -> reason
      _event -> nil
    end)
  end

  defp text_or_nothing(state, ""),
    do: {:error, Messages.render(state.messages, :summary_empty, [])}

  defp text_or_nothing(_state, text), do: {:ok, text}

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

  defp compacted(state, plan, summary, provider_usage, from, request_id, trigger) do
    # Read back only when asked for: a summary nobody asked to structure
    # that happens to contain a `Decisions` heading is prose.
    sections = if state.compaction.summary_sections, do: compaction_sections(state, summary)

    # Measured here because it is the last moment it can be: appending the entry
    # below makes the position unmeasured until the next response. An entry count
    # says how much transcript went; the reason to compact is the window.
    tokens = Context.compacted(context(state), Core.entries(state), plan.elder, summary)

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

    usage = summary_error_usage(state, result, compacting.request_id)
    recovery = if compacting.retry_strategy, do: "exhausted", else: "unavailable"
    failure = if summary_finish_reason(result) == "length", do: :length, else: :other

    state =
      Core.append(state, {:error, failure_payload(compacting, result, recovery), usage})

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

  defp failure_payload(compacting, result, recovery) do
    %{
      "reason" => "compaction failed",
      "request_id" => compacting.request_id,
      "trigger" => Atom.to_string(compacting.trigger),
      "summary_request" => compacting.diagnostics,
      "summary_finish_reason" => summary_finish_reason(result),
      "recovery" => recovery
    }
  end

  defp summary_finish_reason({:crashed, _reason}), do: "crashed"

  defp summary_finish_reason({outcome, events} = result) do
    case {summary_failure(result), outcome, List.last(events)} do
      {nil, :ok, {:done, reason}} when reason in [:length, :stop, :tool_calls, :content_filter] ->
        Atom.to_string(reason)

      {nil, :ok, {:done, _reason}} ->
        "other_terminal_reason"

      {nil, :ok, _event} ->
        "incomplete"

      {reason, _, _event} ->
        reason |> ProviderError.category() |> Atom.to_string()
    end
  end

  defp summary_error_usage(_state, {:crashed, _reason}, _request_id), do: nil

  defp summary_error_usage(state, {_outcome, events}, request_id) do
    case summary_usage(events) do
      usage when map_size(usage) > 0 ->
        usage
        |> Usage.normalize(state.compaction.summary_model || state.model)
        |> Map.put("request_id", request_id)

      _missing ->
        nil
    end
  end

  @doc "Formats a compaction failure for display."
  @spec describe(reason :: term()) :: String.t()
  def describe(reason) when is_binary(reason), do: reason
  def describe(reason), do: inspect(reason)
end
