defmodule Lemieux.Session.DocumentRequest do
  @moduledoc false

  alias Lemieux.Clock
  alias Lemieux.OpenTelemetry
  alias Lemieux.RequestSnapshot
  alias Lemieux.Session.Accounting
  alias Lemieux.Session.Audit
  alias Lemieux.Session.Core
  alias Lemieux.Session.Document
  alias Lemieux.Session.Instrumentation
  alias Lemieux.Session.Requests
  alias Lemieux.Session.State
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Usage

  @doc "Checks the revision and reserves a single-use provider request for a document."
  @spec start(
          state :: State.t(),
          from :: GenServer.from() | (State.t(), term() -> State.t()),
          namespace :: String.t(),
          revision :: non_neg_integer(),
          request :: Lemieux.Request.t(),
          build :: (term() -> term()),
          opts :: keyword()
        ) :: {:noreply, State.t()} | {:reply, {:error, term()}, State.t()}
  def start(state, from, namespace, revision, request, build, opts) do
    request = %{
      request
      | tools: [],
        context:
          Map.merge(request.context, %{
            single_use: true,
            execution: state.execution,
            route_result_sink: self(),
            route_task_supervisor: Sup.task_supervisor(state.supervisor)
          })
    }

    with true <- available?(state, opts),
         :ok <- current(state, opts[:if_current]),
         {:ok, %{revision: ^revision}} <- Document.read(state.reversed_entries, namespace),
         {:ok, state} <- Accounting.reserve_request(state, request, opts[:max_estimated_cost_usd]) do
      dispatch(state, from, namespace, revision, request, build, opts)
    else
      false -> {:reply, {:error, :busy}, state}
      {:ok, _document} -> {:reply, {:error, :conflict}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp current(_state, nil), do: :ok
  defp current(%{model: model, reversed_entries: [%{id: id} | _]}, {model, id}), do: :ok
  defp current(_state, _stale), do: {:error, :conflict}

  defp available?(state, opts) do
    if opts[:yield_to_input] == true, do: Core.status(state) == :idle, else: available?(state)
  end

  # A stop hook runs after the ordinary provider has ended. Holding that hook
  # while this request runs prevents a new turn spending the same remaining
  # cost allowance; no background reservation can race the next prompt.
  defp available?(%{hook_task: %{action: {:stop, _reason}}} = state),
    do: Core.status(%{state | hook_task: nil}) == :idle

  defp available?(state), do: Core.status(state) == :idle

  defp dispatch(state, from, namespace, revision, request, build, opts) do
    state = Audit.prepare_harness_snapshot(state, request)

    snapshot =
      request
      |> RequestSnapshot.build(
        Audit.request_snapshot_opts(state,
          kind: Keyword.get(opts, :kind, :document),
          catalog: [],
          auxiliary: true
        )
      )

    state = Core.append(state, {:request, snapshot, nil})
    request_id = RequestSnapshot.id(snapshot)
    route = Requests.provider_route(%{state | model: request.model}, snapshot)
    provider = state.provider

    metadata =
      Instrumentation.telemetry_metadata(state, %{request_id: request_id, kind: :document})

    session = self()
    ref = make_ref()

    OpenTelemetry.bind_document_parent(
      state.id,
      request_id,
      Keyword.get(opts, :open_telemetry_parent_contexts, [])
    )

    # Like an ordinary turn, this provider request belongs to the session.
    # terminate/2 cannot run after :kill, so an unlinked task would keep calling
    # the provider after its only writer and timeout owner had disappeared.
    # The session traps exits; a task crash is still handled through its monitor.
    task =
      Task.Supervisor.async(Sup.task_supervisor(state.supervisor), fn ->
        OpenTelemetry.with_context(route.id, :document, request_id, fn ->
          Accounting.run_provider(
            provider,
            route,
            request,
            metadata,
            &send(session, {:document_event, ref, &1})
          )
        end)
      end)

    timer =
      Clock.send_after(
        state.clock,
        session,
        {:document_timeout, ref},
        Keyword.get(opts, :timeout_ms, 30_000)
      )

    pending = %{
      from: from,
      yield_to_input?: opts[:yield_to_input] == true,
      namespace: namespace,
      revision: revision,
      build: build,
      request_id: request_id,
      model: request.model,
      task: task,
      ref: ref,
      timer: timer,
      text: [],
      message: nil,
      usage: nil,
      outcome: nil
    }

    {:noreply, %{state | document_request: pending}}
  end

  @doc "Accumulates provider events for the pending document update."
  @spec event(state :: State.t(), event :: term()) :: State.t()
  def event(state, {:text_delta, text}),
    do: update(state, :text, [text | state.document_request.text])

  def event(state, {:message, message}), do: update(state, :message, message)

  def event(state, {:usage, usage}) when is_map(usage),
    do: update(state, :usage, Usage.normalize(usage, state.document_request.model))

  def event(state, {:response_metadata, metadata}),
    do:
      Core.emit(
        state,
        {:response_metadata, Map.put(metadata, :request_id, state.document_request.request_id)}
      )

  def event(%{document_request: %{outcome: {:error, _}}} = state, {:done, _reason}), do: state
  def event(state, {:done, _reason}), do: update(state, :outcome, :ok)
  def event(state, {:error, reason}), do: update(state, :outcome, {:error, reason})
  def event(state, {:tool_call, _call}), do: update(state, :outcome, {:error, :tools_refused})
  def event(state, _event), do: state

  defp update(state, key, value),
    do: %{state | document_request: Map.put(state.document_request, key, value)}

  @doc "Settles the request and checkpoints the document outcome before replying."
  @spec finish(state :: State.t(), returned :: term()) :: State.t()
  def finish(state, returned) do
    pending = state.document_request
    Clock.cancel(state.clock, pending.timer)
    OpenTelemetry.drop_document(state.id, pending.request_id)
    result = outcome(pending, returned)
    value = build(pending.build, result)
    # A missing price never becomes free after resume. Even a crash or invalid
    # builder checkpoints unknown usage alongside the previous document value.
    usage =
      (pending.usage || Map.put(Usage.normalize(%{}, pending.model), "usage_reported", false))
      |> Map.put("request_id", pending.request_id)
      |> Map.put("source", "document")

    state = Accounting.account_external_usage(state, usage)
    {:ok, current} = Document.read(state.reversed_entries, pending.namespace)
    {reply, stored} = checkpoint(value, current, pending)
    state = Core.append(state, {:extension_state, stored, usage})
    # This usage changes cumulative spend, not the current conversation's
    # measured context position. Consumers refresh from the durable entry.
    deliver(%{state | document_request: nil}, pending.from, reply, returned)
  end

  # Internal reviews have a continuation in place of a blocked caller.
  # Only a session cancellation owns the terminal event. A provider can
  # itself return {:error, :cancelled}, which still needs a decision.
  defp deliver(state, resume, _reply, :cancelled) when is_function(resume, 2), do: state

  defp deliver(state, resume, reply, _returned) when is_function(resume, 2),
    do: resume.(state, reply)

  defp deliver(state, from, reply, _returned) do
    GenServer.reply(from, reply)
    state
  end

  defp checkpoint({:ok, value}, %{revision: revision}, %{revision: revision} = pending),
    do: Document.checkpoint(pending.namespace, revision, revision, value)

  defp checkpoint(_value, current, pending) do
    error = if current.revision != pending.revision, do: :conflict, else: :invalid_document
    previous = current.value || %{}
    # Preserve the winning writer while recording the operation we still paid for.
    {{:error, error}, payload(pending.namespace, current.revision + 1, previous)}
  end

  defp payload(namespace, revision, value),
    do: %{"version" => 1, "namespace" => namespace, "revision" => revision, "value" => value}

  defp build(builder, result) do
    value = builder.(result)

    case Document.validate("result", value) do
      :ok -> {:ok, value}
      {:error, _reason} = error -> error
    end
  catch
    _kind, _reason -> {:error, :invalid_document}
  end

  defp outcome(%{from: resume}, :cancelled) when is_function(resume, 2), do: :cancelled
  defp outcome(_pending, :cancelled), do: {:error, :cancelled}
  defp outcome(_pending, :timeout), do: {:error, :timeout}
  defp outcome(%{outcome: {:error, reason}}, _returned), do: {:error, reason}
  defp outcome(_pending, {:error, reason}), do: {:error, reason}

  defp outcome(%{outcome: :ok} = pending, :ok) do
    text = text(pending)
    if String.trim(text) == "", do: {:error, :empty_response}, else: {:ok, text}
  end

  defp outcome(_pending, _returned), do: {:error, :incomplete_stream}

  defp text(%{message: %{"content" => content}}) when is_list(content),
    do:
      Enum.map_join(content, fn
        %{"type" => "text", "text" => text} -> text
        _block -> ""
      end)

  defp text(pending), do: pending.text |> Enum.reverse() |> Enum.join()

  @doc "Stops the pending document task and settles the cancellation."
  @spec cancel(state :: State.t(), reason :: term()) :: State.t()
  def cancel(%{document_request: nil} = state, _reason), do: state

  def cancel(state, reason) do
    Task.shutdown(state.document_request.task, 0)
    finish(state, reason)
  end
end
