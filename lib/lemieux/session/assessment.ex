defmodule Lemieux.Session.Assessment do
  @moduledoc false

  alias Lemieux.JobBudget
  alias Lemieux.Provider
  alias Lemieux.Request
  alias Lemieux.Session
  alias Lemieux.Session.Accounting
  alias Lemieux.Session.Core
  alias Lemieux.Usage

  @namespace "lemieux.subagent.progress"

  # Check before queueing for a scarce slot. Commit only once admitted, with
  # a second check against whatever the worker has spent in the meantime.
  # A queued check can then disappear without consuming a request.
  @doc "Runs a child progress assessment through the session's provider accounting."
  @spec run(
          session :: pid(),
          provider :: Provider.t(),
          request :: Request.t(),
          emit :: Provider.emit()
        ) ::
          :ok | {:error, term()}
  def run(session, provider, request, emit) do
    ctx = Session.delegation_context(session)
    model = request.model

    request = %{
      request
      | context:
          Map.merge(request.context, %{
            single_use: true,
            execution: ctx.execution || JobBudget.execution(ctx.job_budget)
          })
    }

    estimate = Provider.reservation(provider, request)
    id = Lemieux.ID.generate()

    with :ok <- call(session, {:check, model, estimate}) do
      route = %{
        limiter: ctx.provider_limiter,
        limit_key:
          Accounting.provider_limit_key(Map.merge(ctx, %{provider: provider, model: model})),
        root_session_id: ctx.root_session_id,
        input_bytes: Request.input_bytes(request)
      }

      metadata = %{
        kind: :auxiliary,
        session_id: ctx.id,
        root_session_id: ctx.root_session_id,
        request_id: id,
        model: model,
        provider: Lemieux.ModelSpec.provider(model)
      }

      record = fn event ->
        record_usage(session, id, event)
        emit.(event)
      end

      try do
        Accounting.run_admitted(route, request.params, metadata, record, fn ->
          with :ok <- call(session, {:reserve, model, estimate, id}), do: {:ok, provider, request}
        end)
      after
        call(session, {:finish, id})
      end
    end
  end

  defp record_usage(session, id, {:usage, usage}), do: call(session, {:usage, id, usage})
  defp record_usage(_session, _id, _event), do: :ok

  defp call(session, action), do: GenServer.call(session, {:assessment, action})

  @doc "Handles the assessment owner's reservation and settlement messages."
  @spec handle(state :: map(), owner :: pid(), action :: term()) :: {:reply, term(), map()}
  def handle(state, _owner, {:check, model, estimate}) do
    {:reply, check(state, model, estimate), state}
  end

  def handle(state, owner, {:reserve, model, estimate, id}) do
    with :ok <- check(state, model, estimate),
         true <- Process.alive?(owner),
         {:ok, lease} <- JobBudget.reserve(state.job_budget, estimate, 1) do
      charge = %{
        monitor: Process.monitor(owner),
        owner: owner,
        lease: lease,
        id: id,
        estimate: estimate,
        model: model,
        usage: nil
      }

      {:reply, :ok, checkpoint(%{state | assessment: charge}, "charge_started", nil)}
    else
      false -> {:reply, {:error, :cancelled}, state}
      {:error, reason} when is_map(reason) -> {:reply, {:error, {:job_budget, reason}}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle(%{assessment: %{id: id, model: model}} = state, _owner, {:usage, id, usage})
      when is_map(usage),
      do: {:reply, :ok, put_in(state.assessment.usage, Usage.normalize(usage, model))}

  def handle(%{assessment: %{owner: owner, id: id}} = state, owner, {:finish, id}),
    do: {:reply, :ok, settle(state)}

  def handle(state, _owner, :close), do: {:reply, :ok, cancel(state)}
  def handle(state, _owner, _stale), do: {:reply, {:error, :cancelled}, state}

  defp check(%{assessment: nil, id: id, root_session_id: root} = state, model, estimate)
       when id != root do
    case Accounting.session_budget(state, model, estimate) do
      :ok ->
        case JobBudget.check(state.job_budget, estimate, 1) do
          :ok -> :ok
          {:error, reason} -> {:error, {:job_budget, reason}}
        end

      {:error, reason} ->
        {:error, {:child_budget, reason}}
    end
  end

  defp check(_state, _model, _estimate), do: {:error, :cancelled}

  @doc "Cancels a child assessment while leaving the root session alone."
  @spec cancel(state :: map()) :: map()
  def cancel(%{id: id, root_session_id: id} = state), do: state

  def cancel(%{assessment: %{owner: owner}} = state) do
    Process.exit(owner, :kill)
    %{settle(state) | assessment: :closed}
  end

  def cancel(state), do: %{state | assessment: :closed}

  @doc "Settles any outstanding assessment charge and removes its monitor."
  @spec settle(state :: map()) :: map()
  def settle(%{assessment: charge} = state) do
    Process.demonitor(charge.monitor, [:flush])

    usage =
      charge.usage || Map.merge(Usage.empty(), %{"cost_usd" => nil, "usage_reported" => false})

    JobBudget.settle(state.job_budget, charge.lease, Usage.cost_usd(usage))

    state
    |> Accounting.account_document_usage(usage)
    |> checkpoint("charge_closed", usage)
    |> Core.emit({:usage, usage})
    |> Map.put(:assessment, nil)
  end

  # A receipt is a side entry. Putting it into the conversation as another
  # turn would associate the worker's eventual answer with the judge's call.
  defp checkpoint(%{assessment: charge} = state, field, usage) do
    payload = %{
      "version" => 1,
      "namespace" => @namespace,
      "revision" => state.next_seq,
      "value" => %{"model" => charge.model},
      field => charge.id
    }

    state
    |> Core.append({:extension_state, payload, usage})
    |> Accounting.checkpoint_job()
  end

  @doc "Recognizes the transcript receipt for a progress assessment."
  @spec receipt?(entry :: Lemieux.Entry.t()) :: boolean()
  def receipt?(%{type: :extension_state, payload: %{"namespace" => @namespace}}), do: true
  def receipt?(_entry), do: false
end
