defmodule Lemieux.Session.Accounting do
  @moduledoc false

  alias Lemieux.Context
  alias Lemieux.Entry
  alias Lemieux.JobBudget
  alias Lemieux.Messages
  alias Lemieux.ModelSpec
  alias Lemieux.Provider
  alias Lemieux.Provider.Admission
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Request
  alias Lemieux.Session.Compacting
  alias Lemieux.Session.Core
  alias Lemieux.Session.Document
  alias Lemieux.Session.Instrumentation
  alias Lemieux.Session.Recovery
  alias Lemieux.Session.State
  alias Lemieux.Session.ToolWave
  alias Lemieux.Telemetry
  alias Lemieux.Usage

  @doc "Recognizes transcript entries that consume one request from the budget."
  @spec request?(entry :: Entry.t()) :: boolean()
  def request?(%Entry{type: :request}), do: true

  def request?(%Entry{
        type: :extension_state,
        payload: %{
          "namespace" => "lemieux.subagent.progress",
          "charge_started" => _
        }
      }),
      do: true

  def request?(_entry), do: false

  @doc "Checks both session and job allowances for the next provider request."
  @spec request_budget(state :: State.t(), request :: Lemieux.Request.t()) ::
          :ok | {:error, map()}
  def request_budget(state, request) do
    estimate = estimate(state, request)

    with :ok <- session_budget(state, request.model, estimate),
         do: JobBudget.check(state.job_budget, estimate, 1)
  end

  @doc "Reserves the request's estimated cost and a job slot before dispatch."
  @spec reserve_request(
          state :: State.t(),
          request :: Lemieux.Request.t(),
          limit :: number() | nil
        ) :: {:ok, State.t()} | {:error, map() | :estimate_unavailable_or_too_high}
  def reserve_request(state, request, limit \\ nil) do
    estimate =
      if is_nil(limit),
        do: estimate(state, request),
        else: Provider.reservation(state.provider, request)

    with :ok <- within_limit(estimate, limit),
         :ok <- session_budget(state, request.model, estimate),
         {:ok, lease} <- JobBudget.reserve(state.job_budget, estimate, 1) do
      {:ok, checkpoint_job(%{state | job_lease: lease, request_estimate: estimate})}
    end
  end

  defp within_limit(_estimate, nil), do: :ok

  defp within_limit(estimate, limit)
       when is_number(estimate) and estimate >= 0 and estimate <= limit, do: :ok

  defp within_limit(_estimate, _limit), do: {:error, :estimate_unavailable_or_too_high}

  defp estimate(%{max_cost_usd: nil, job_budget: nil}, _request), do: 0
  defp estimate(state, request), do: Provider.reservation(state.provider, request)

  # The worker and a progress assessment can both be in flight. The child
  # serializes reservations and counts each dispatch exactly once, including
  # failed calls that never produced output.
  @doc "Checks the session request and cost limits including unsettled work."
  @spec session_budget(state :: map(), model :: String.t(), estimate :: number() | nil) ::
          :ok | {:error, map()}
  def session_budget(%{request_count: n, max_requests: cap}, model, _estimate)
      when is_integer(cap) and n >= cap,
      do: {:error, %{kind: :requests, spent: n, estimate: 1, cap: cap, model: model}}

  def session_budget(%{max_cost_usd: nil}, _model, _estimate), do: :ok

  def session_budget(state, model, estimate) do
    spent = spent(state)
    pending = if state.request_cost_pending?, do: state.request_estimate, else: 0
    assessment = if is_map(state.assessment), do: state.assessment.estimate, else: 0

    if is_number(spent) and is_number(estimate) and is_number(pending) and
         is_number(assessment) and spent + pending + assessment + estimate <= state.max_cost_usd,
       do: :ok,
       else: {:error, %{spent: spent, estimate: estimate, cap: state.max_cost_usd, model: model}}
  end

  @doc "Persists the latest job budget through the session that owns it."
  @spec checkpoint_job(state :: State.t()) :: State.t()
  def checkpoint_job(%{job_budget_owned?: false} = state) do
    JobBudget.checkpoint(state.job_budget)
    state
  end

  def checkpoint_job(state) do
    value =
      state.job_budget
      |> JobBudget.snapshot()
      |> Map.new(fn {key, value} ->
        {Atom.to_string(key), value}
      end)

    {:ok, document} = Document.read(state.reversed_entries, JobBudget.namespace())

    if value == document.value do
      state
    else
      Core.append(
        state,
        {:extension_state,
         %{
           "version" => 1,
           "namespace" => JobBudget.namespace(),
           "revision" => document.revision + 1,
           "value" => value
         }, nil}
      )
    end
  end

  defp settle_request(state, usage) do
    JobBudget.settle(state.job_budget, state.job_lease, Usage.cost_usd(usage))
    checkpoint_job(%{state | job_lease: nil})
  end

  @doc "Runs a provider request under the selected route's admission policy."
  @spec run_provider(
          provider :: Provider.t(),
          route :: map(),
          request :: Request.t(),
          metadata :: map(),
          emit :: Provider.emit()
        ) :: :ok | {:error, term()}
  def run_provider(provider, route, request, metadata, emit) do
    run_admitted(route, request.params, metadata, emit, fn -> {:ok, provider, request} end)
  end

  @doc "Acquires provider capacity before fetching and running the request."
  @spec run_admitted(
          route :: map(),
          params :: keyword(),
          metadata :: map(),
          emit :: Provider.emit(),
          fetch :: (-> {:ok, Provider.t(), Request.t()} | {:error, term()})
        ) :: :ok | {:error, term()}
  def run_admitted(%{limiter: nil}, _params, metadata, emit, fetch),
    do: dispatch(fetch, metadata, emit)

  def run_admitted(route, params, metadata, emit, fetch) do
    %{limiter: limiter, limit_key: key, root_session_id: root_session_id} = route
    limiter_metadata = Map.put(metadata, :root_session_id, root_session_id)
    waiting_at = Telemetry.start([:provider_limiter, :wait], limiter_metadata)

    checkout =
      Admission.checkout(
        limiter,
        key,
        root_session_id,
        Request.admission_weight(route.input_bytes, params)
      )

    case checkout do
      {:ok, lease} ->
        Telemetry.stop(
          [:provider_limiter, :wait],
          waiting_at,
          Map.put(limiter_metadata, :outcome, :granted)
        )

        try do
          result =
            dispatch(fetch, metadata, fn event ->
              penalize_provider(limiter, key, event)
              reconcile_provider_usage(limiter, lease, event)
              emit.(event)
            end)

          penalize_provider(limiter, key, result)
          result
        after
          Admission.release(limiter, lease)
        end

      {:error, reason} ->
        Telemetry.stop(
          [:provider_limiter, :wait],
          waiting_at,
          Map.put(limiter_metadata, :outcome, :rejected)
        )

        {:error, {:provider_admission, reason}}
    end
  end

  defp dispatch(fetch, metadata, emit) do
    with {:ok, provider, request} <- fetch.(),
         do: run_provider_request(provider, request, metadata, emit)
  end

  defp run_provider_request(provider, request, metadata, emit) do
    context =
      Instrumentation.correlation(metadata)
      |> Map.merge(Map.take(request.context, [:request_local_tail, :single_use]))
      |> Map.put(:route_result_sink, request.context[:route_result_sink])
      |> Map.put(:route_task_supervisor, request.context[:route_task_supervisor])
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    context =
      Map.merge(context, %{
        execution: request.context[:execution],
        execution_kind: metadata[:kind] || :turn
      })

    request = %{request | context: context}
    started_at = Telemetry.start([:provider, :request], metadata)
    terminal_ref = make_ref()

    try do
      result =
        Lemieux.Execution.run_provider(provider, request, fn event ->
          if match?({:error, _reason}, event), do: send(self(), {terminal_ref, event})
          emit.(timed_usage(event, started_at, metadata))
        end)

      outcome = terminal_error(terminal_ref) || result

      Telemetry.stop(
        [:provider, :request],
        started_at,
        Map.merge(metadata, provider_outcome(outcome))
      )

      result
    catch
      kind, reason ->
        Telemetry.exception([:provider, :request], started_at, metadata, kind)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp timed_usage({:usage, usage}, started_at, %{kind: :turn}) when is_map(usage) do
    case Map.get(usage, :output_tokens) || Map.get(usage, "output_tokens") do
      count when is_integer(count) and count >= 0 ->
        duration = System.monotonic_time() - started_at
        micros = System.convert_time_unit(duration, :native, :microsecond)
        {:usage, Map.put(usage, "request_duration_us", micros)}

      _unmeasured ->
        {:usage, usage}
    end
  end

  defp timed_usage(event, _started_at, _metadata), do: event

  defp provider_outcome(:ok), do: %{outcome: :ok}

  defp provider_outcome({:error, reason}),
    do: %{outcome: :error, reason_category: ProviderError.category(reason)}

  defp provider_outcome(_other), do: %{outcome: :invalid_return}

  defp terminal_error(ref) do
    receive do
      {^ref, {:error, _reason} = error} -> error
    after
      0 -> nil
    end
  end

  defp reconcile_provider_usage(limiter, lease, {:usage, usage}) when is_map(usage) do
    input = nonnegative_tokens(usage, "input_tokens", :input_tokens)
    output = nonnegative_tokens(usage, "output_tokens", :output_tokens)
    Admission.reconcile(limiter, lease, input + output)
  end

  defp reconcile_provider_usage(_limiter, _lease, _event), do: :ok

  defp penalize_provider(limiter, key, {:error, reason}) do
    case ProviderError.retry_after_ms(reason) do
      retry_after_ms when is_integer(retry_after_ms) ->
        Admission.penalize(limiter, key, retry_after_ms)

      nil ->
        :ok
    end
  end

  defp penalize_provider(_limiter, _key, _event_or_result), do: :ok

  defp nonnegative_tokens(usage, string_key, atom_key) do
    case Map.get(usage, string_key) || Map.get(usage, atom_key) do
      value when is_integer(value) and value >= 0 -> value
      _unknown -> 0
    end
  end

  @doc "Derives the admission key from the host override or current model route."
  @spec provider_limit_key(
          state ::
            %{
              required(:provider) => Provider.t(),
              required(:model) => String.t(),
              optional(atom()) => term()
            }
            | %{required(:provider_limit_key) => term(), optional(atom()) => term()}
        ) :: term()
  def provider_limit_key(%{provider_limit_key: fun, provider: provider, model: model})
      when is_function(fun, 2),
      do: fun.(provider, model)

  def provider_limit_key(%{provider_limit_key: key}) when key != :default,
    do: key

  def provider_limit_key(%{provider: provider, model: model}),
    do: {elem(provider, 0), ModelSpec.provider(model), model}

  @doc "Returns the known spend only when all charge receipts are accounted for."
  @spec measured_spend(entries :: [Lemieux.Entry.t()]) :: number() | nil
  def measured_spend(entries) do
    case receipts(entries) do
      {:complete, cost} -> cost
      :missing -> nil
    end
  end

  # Providers without prices may still report every token. A missing
  # receipt also makes the token totals incomplete.
  @doc "Checks for unsettled dispatches before totaling transcript costs."
  @spec receipts(entries :: [Entry.t()]) :: {:complete, number() | nil} | :missing
  def receipts(entries) do
    # Every dispatched request can incur cost even if the stream ended before
    # its first word. Older assistant/summary usage may only identify the
    # preceding request by position.
    {_last_id, missing} =
      Enum.reduce(entries, {nil, MapSet.new()}, fn
        %Entry{type: :extension_state, payload: %{"charge_started" => id}}, {last, missing} ->
          {last, MapSet.put(missing, {:charge, id})}

        %Entry{type: :extension_state, payload: %{"charge_closed" => id}}, {last, missing} ->
          {last, MapSet.delete(missing, {:charge, id})}

        %Entry{type: :request, payload: %{"id" => id}}, {_last_id, missing} ->
          {id, MapSet.put(missing, id)}

        %Entry{usage: %{"request_id" => id}}, {last_id, missing} when is_binary(id) ->
          {last_id, MapSet.delete(missing, id)}

        %Entry{type: type, usage: usage, payload: payload}, {last_id, missing}
        when type in [:assistant, :compaction] and is_map(usage) ->
          {last_id, MapSet.delete(missing, payload["request_id"] || last_id)}

        _, acc ->
          acc
      end)

    if MapSet.size(missing) > 0, do: :missing, else: {:complete, known_spend(entries)}
  end

  defp known_spend(entries) do
    Enum.reduce_while(entries, 0.0, fn
      %Entry{type: :tool_result, payload: %{"cost" => %{"usd" => cost}}}, total
      when is_number(cost) and cost >= 0 ->
        {:cont, total + cost}

      %Entry{type: :tool_result, payload: %{"cost" => _unknown}}, _total ->
        {:halt, nil}

      %Entry{type: :tool_result}, total ->
        {:cont, total}

      %Entry{type: :compaction, payload: %{"summary" => nil, "request_id" => nil}}, total ->
        {:cont, total}

      %Entry{type: type, usage: nil}, _total when type in [:assistant, :compaction] ->
        {:halt, nil}

      %Entry{type: :error, payload: %{"reason" => "compaction failed"}, usage: nil}, _total ->
        {:halt, nil}

      %Entry{usage: nil}, total ->
        {:cont, total}

      %Entry{usage: usage}, total ->
        case Usage.cost_usd(usage) do
          cost when is_number(cost) -> {:cont, total + cost}
          nil -> {:halt, nil}
        end
    end)
  end

  # A helper may be killed without a result. A pending charge makes the
  # next admission fail closed, while the underlying total can still
  # accumulate unrelated usage. Only the reserving process can close it.
  @doc "Withholds the session total while an external charge is outstanding."
  @spec spent(state :: State.t()) :: number() | nil
  def spent(%{external_charges: charges}) when map_size(charges) > 0, do: nil
  def spent(state), do: state.spent_usd

  @doc "Reserves, settles or releases a charge tied to a document revision."
  @spec document_charge(
          state :: State.t(),
          key :: tuple(),
          action :: {:reserve, number()} | :settle | :release | nil,
          usage :: map() | nil
        ) :: {:ok, State.t(), map()} | {:error, atom()}
  def document_charge(state, _key, nil, _usage), do: {:ok, state, %{}}

  def document_charge(state, {owner, name, revision}, {:reserve, estimate}, nil)
      when is_nil(estimate) or (is_number(estimate) and estimate >= 0) do
    cap = state.max_cost_usd
    current = spent(state)

    allowed =
      is_nil(cap) or
        (is_number(current) and is_number(estimate) and estimate > 0 and current + estimate <= cap)

    if allowed and charge_owner?(state, owner) do
      id = Lemieux.ID.generate()
      charges = Map.put(state.external_charges, {owner, name, revision + 1}, id)
      {:ok, %{state | external_charges: charges}, %{"charge_started" => id}}
    else
      {:error, :charge_denied}
    end
  end

  def document_charge(state, key, action, usage)
      when (action == :settle and is_map(usage)) or (action == :release and is_nil(usage)) do
    case Map.pop(state.external_charges, key) do
      {nil, _} -> {:error, :invalid_charge}
      {id, charges} -> {:ok, %{state | external_charges: charges}, %{"charge_closed" => id}}
    end
  end

  def document_charge(_, _, _, _), do: {:error, :invalid_charge}

  defp charge_owner?(%{hook_task: %{action: {:prepare_next_turn, _}, task: %{pid: pid}}}, pid),
    do: true

  defp charge_owner?(state, _), do: Core.status(state) == :idle

  @doc "Settles the request reservation before recording external usage."
  @spec account_external_usage(state :: State.t(), usage :: map()) :: State.t()
  def account_external_usage(state, usage) do
    state |> settle_request(usage) |> account_document_usage(usage)
  end

  @doc "Adds a document's recorded usage to session spending."
  @spec account_document_usage(state :: State.t(), usage :: map()) :: State.t()
  def account_document_usage(state, usage) do
    spent =
      case {state.spent_usd, Usage.cost_usd(usage)} do
        {current, cost} when is_number(current) and is_number(cost) -> current + cost
        _unknown -> nil
      end

    %{state | spent_usd: spent}
  end

  # Parent and child account independently for admission and budget, but a person
  # watching the root run paid for both. The direct value above keeps the parent
  # budget's established semantics; this is the explicit split for front ends.
  # Which entries carry delegated usage is `Lemieux.Context.delegated_usages/1`'s
  # rule, shared rather than restated.
  @doc "Reports direct and delegated usage separately and in total."
  @spec usage_summary(
          state :: State.t(),
          context :: Context.t(),
          delegated_usages :: [map()] | nil
        ) :: map()
  def usage_summary(state, context, delegated_usages \\ nil) do
    direct = %{
      "input_tokens" => context.spent.input,
      "output_tokens" => context.spent.output,
      "cache_read_tokens" => context.spent.cached,
      "cache_write_tokens" => context.spent.cache_write,
      "cost_usd" => spent(state)
    }

    usages =
      if is_list(delegated_usages),
        do: delegated_usages,
        else: state.reversed_entries |> Context.delegated_usages() |> Enum.reverse()

    delegated = Usage.sum(usages)

    %{direct: direct, delegated: delegated, total: Usage.add(direct, delegated)}
  end

  @doc "Settles a provider request and clears the pending charge."
  @spec account_usage(state :: State.t(), usage :: map()) :: State.t()
  def account_usage(state, usage) do
    state = settle_request(state, usage)

    spent =
      case {state.spent_usd, Usage.cost_usd(usage)} do
        {spent, cost} when is_number(spent) and is_number(cost) -> spent + cost
        _unknown -> nil
      end

    %{state | spent_usd: spent, request_cost_pending?: false}
  end

  @doc "Settles the tool reservation against its outcome and reported cost."
  @spec account_tool_cost(state :: State.t(), result :: map()) :: {State.t(), map()}
  def account_tool_cost(state, result) do
    {reservation, leases} = Map.pop(state.job_tool_leases, result.call_id)
    actual = reported_tool_cost(result)

    {state, result} =
      case reservation do
        {lease, estimate} ->
          settle_reserved_tool(state, lease, estimate, actual, result)

        nil ->
          {account_unreserved_tool_cost(state, result), result}
      end

    state =
      state
      |> Map.put(:job_tool_leases, leases)
      |> checkpoint_job()

    {state, result}
  end

  defp settle_reserved_tool(state, lease, estimate, actual, result) do
    free? =
      estimate == 0 or
        result.outcome in [:denied, :invalid_arguments, :unavailable, :budget]

    measured = actual || if(free? and not Map.has_key?(result, :cost), do: 0)
    JobBudget.settle(state.job_budget, lease, measured)

    result =
      if not free? and is_nil(actual),
        do: Map.put(result, :cost, %{"usd" => nil}),
        else: result

    {apply_direct_tool_cost(state, measured), result}
  end

  defp reported_tool_cost(%{cost: %{"usd" => cost}}) when is_number(cost) and cost >= 0, do: cost
  defp reported_tool_cost(_result), do: nil

  defp apply_direct_tool_cost(state, cost) when is_number(cost) and cost >= 0 do
    spent = if is_number(state.spent_usd), do: state.spent_usd + cost
    %{state | spent_usd: spent}
  end

  defp apply_direct_tool_cost(state, _unknown), do: %{state | spent_usd: nil}

  defp account_unreserved_tool_cost(state, %{cost: %{"usd" => cost}})
       when is_number(cost) and cost >= 0,
       do: apply_direct_tool_cost(state, cost)

  defp account_unreserved_tool_cost(state, %{cost: _unknown}), do: %{state | spent_usd: nil}
  defp account_unreserved_tool_cost(state, _result), do: state

  @doc "Accounts for a summary request or records its missing usage after a crash."
  @spec account_compaction(state :: State.t(), result :: {term(), term()}) :: State.t()
  def account_compaction(state, {:crashed, _reason}), do: account_missing_usage(state)

  def account_compaction(state, {_outcome, events}) do
    case Compacting.summary_usage(events) do
      usage when map_size(usage) > 0 ->
        account_usage(
          state,
          Usage.normalize(usage, state.compaction.summary_model || state.model)
        )

      _missing ->
        account_missing_usage(state)
    end
  end

  @doc "Settles an outstanding request whose provider supplied no usage."
  @spec account_missing_usage(state :: State.t()) :: State.t()
  def account_missing_usage(%{request_cost_pending?: true} = state) do
    JobBudget.settle(state.job_budget, state.job_lease, nil)
    checkpoint_job(%{state | spent_usd: nil, request_cost_pending?: false, job_lease: nil})
  end

  def account_missing_usage(state), do: state

  # Preparation can change the estimate after retry admission. If that makes
  # dispatch impossible, finish the failed attempt with its original typed
  # error; replacing it with a budget stop loses the host's retry-after signal.
  @doc "Stops a turn at its budget limit, preserving a pending retry failure."
  @spec budget_stop(state :: State.t(), payload :: map()) :: State.t()
  def budget_stop(%{retry_failure: {turn, reason}} = state, _payload) do
    Recovery.fold(%{state | turn: turn, retry_failure: nil, retry_note: nil}, {:error, reason})
  end

  def budget_stop(state, payload) do
    state
    |> Map.merge(%{turn: nil, turn_ref: nil, task: nil})
    |> ToolWave.stop(
      {:budget, payload},
      Messages.render(state.messages, :budget_stopped, [payload])
    )
  end
end
