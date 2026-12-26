defmodule Lemieux.Session.Compacting.Planning do
  @moduledoc false

  alias Lemieux.Compaction
  alias Lemieux.Compaction.Price
  alias Lemieux.Context
  alias Lemieux.Context.Forecast
  alias Lemieux.Provider
  alias Lemieux.Request
  alias Lemieux.Session.Compacting.Summary
  alias Lemieux.Session.Core
  alias Lemieux.Session.Requests
  alias Lemieux.Session.State
  alias Lemieux.Session.ToolWave
  alias Lemieux.Session.Window

  @doc "Chooses the automatic compaction trigger, respecting backoff and preflight state."
  @spec due?(
          state :: State.t(),
          request :: Request.t(),
          measurement :: Request.measurement() | nil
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
  @spec prune_advice(state :: State.t(), request :: Request.t()) :: State.t()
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
          request :: Request.t(),
          measurement :: Request.measurement() | nil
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
  @doc "Resolves model price bands for the supplied request."
  @spec prices_for(state :: State.t(), request :: Request.t()) :: map()
  def prices_for(%{compaction: %{price_tiers: :auto}} = state, request) do
    case Provider.compaction_price_tiers(state.provider, request) do
      [] -> %{}
      bands -> %{request.model => bands}
    end
  end

  def prices_for(state, _request), do: state.compaction.price_tiers || %{}

  @doc "Checks whether resolved price tiers include non-empty bands for `model`."
  @spec priced?(prices :: map(), model :: String.t() | nil) :: boolean()
  def priced?(prices, model) when is_map(prices) and is_binary(model) do
    case Map.get(prices, model) do
      [_ | _] -> true
      _none -> false
    end
  end

  def priced?(_prices, _model), do: false

  defp price_plan(state, request, before, prices, measurement) do
    sendable = sendable(state, Core.behavior_entries(state), Requests.request_opts(state))

    # A different summary model needs its own rates. Two requests for
    # the same model must agree, since the curve is keyed by model.
    with {:ok, plan} <-
           compaction_plan(state, sendable, priced?: priced?(prices, request.model)),
         summary =
           Summary.request(state, plan, instructions(state, previous_summary(state, plan))),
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
        {:compact, economics} -> {:price, Map.put(economics, :__plan__, plan)}
        :continue -> false
      end
    else
      _unpriced_or_no_plan -> false
    end
  end

  @doc "Computes the session's current position in its context window."
  @spec context(state :: State.t()) :: Context.t()
  def context(state) do
    Context.position({:newest_first, state.reversed_entries}, context_opts(state))
  end

  @doc "Computes context position and delegated usage entries in one pass."
  @spec context_with_delegated(state :: State.t()) :: {Context.t(), [map()]}
  def context_with_delegated(state) do
    Context.position_with_delegated(
      {:newest_first, state.reversed_entries},
      context_opts(state)
    )
  end

  defp context_opts(state) do
    [
      window: Window.known(state),
      planning_window: Window.planning(state),
      compact_at: if(state.compaction.auto_compaction?, do: state.compaction.compact_at),
      price_compaction?:
        state.compaction.auto_compaction? and
          state
          |> prices_for(%Request{model: state.model, params: state.params})
          |> priced?(state.model)
    ]
  end

  # -- the compaction seam ----------------------------------------------------
  #
  # Every call the loop makes into compaction goes through these, so a host's
  # `:compaction` module sees all of them and the shipped default sees the same
  # ones. What stays above and below is the trigger: *when* to summarise is the
  # loop's, because only it knows it is between turns.

  @doc "Asks the selected strategy to split history into a summary and retained tail."
  @spec compaction_plan(state :: State.t(), entries :: [Lemieux.Entry.t()], opts :: keyword()) ::
          {:ok, Compaction.plan()} | :nothing_to_do
  def compaction_plan(state, entries, opts \\ []) do
    {module, cstate} = state.compaction.strategy
    module.plan(cstate, entries, plan_opts(state, opts))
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
  defp plan_opts(state, opts) do
    priced? =
      case Keyword.fetch(opts, :priced?) do
        {:ok, value} when is_boolean(value) ->
          value

        :error ->
          request = %Request{model: state.model, params: state.params}
          state |> prices_for(request) |> priced?(state.model)
      end

    target =
      case {state.compaction.advice, state.compaction.keep_recent_tokens, state.compaction.keep,
            priced?} do
        {%{keep_recent_tokens: value}, _configured, _keep, _priced?} when is_integer(value) ->
          value

        {_advice, nil, nil, true} ->
          20_000

        {_advice, value, _keep, _priced?} ->
          value
      end

    [keep: state.compaction.keep, keep_recent_tokens: target, window: effective_window(state)]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  # The window compaction plans against: the model's own, or the fallback when
  # nobody knows it, and never more than the cap. Only the trigger and the
  # retained tail use this; a status line still reports the model's real window.
  defp effective_window(state), do: Window.planning(state)

  @doc "Snapshots the active compaction strategy for a single projection."
  @spec projection(
          state :: State.t(),
          entries :: [Lemieux.Entry.t()],
          purpose :: :request | :summarization
        ) :: {module(), term()}
  def projection(state, entries, purpose \\ :request) do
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

  @doc "Reads structured sections back out of a summary through the active strategy."
  @spec sections(state :: State.t(), summary :: String.t() | nil) :: Compaction.sections() | nil
  def sections(state, summary) do
    {module, cstate} = state.compaction.strategy
    module.sections(cstate, summary)
  end

  @doc "Builds summariser instructions through the active strategy."
  @spec instructions(state :: State.t(), previous :: String.t() | nil) :: String.t()
  def instructions(state, previous) do
    {module, cstate} = state.compaction.strategy
    module.instructions(cstate, previous, sections: state.compaction.summary_sections)
  end

  @doc "Returns the previous summary visible to the summarisation projection."
  @spec previous_summary(state :: State.t(), plan :: map()) :: String.t() | nil
  def previous_summary(_state, %{previous_summary: previous}), do: previous

  def previous_summary(state, _plan) do
    entries = Core.behavior_entries(state)
    {module, cstate} = projection(state, entries, :summarization)
    module.summary(cstate, entries)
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
      durable = MapSet.new(entries, & &1.id)

      sendable =
        state
        |> sendable(entries)
        |> Enum.reject(&Compaction.projection?/1)
        |> Enum.filter(&MapSet.member?(durable, &1.id))

      if sendable == [] do
        {:reply, {:error, :nothing_to_do}, state}
      else
        {:reply, {:ok, %{entries: length(sendable)}}, cut(state, entries, sendable)}
      end
    else
      {:reply, {:error, :nothing_to_do}, state}
    end
  end

  defp cut(state, entries, sendable) do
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
end
