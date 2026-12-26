defmodule Lemieux.Session.Compacting.Summary do
  @moduledoc false

  alias Lemieux.Compaction
  alias Lemieux.Messages
  alias Lemieux.Provider
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Request
  alias Lemieux.Session.Accounting
  alias Lemieux.Session.Catalog
  alias Lemieux.Session.State
  alias Lemieux.Tool
  alias Lemieux.Usage

  # A summary's output budget. It was 4,096, which a reasoning model at high
  # effort spent entirely on reasoning, so the summary stopped at its length
  # limit and compaction turned itself off. The summarising request now asks
  # for low effort as well; the cap only bounds an explicit host maximum.
  @summary_max_tokens 8_192
  @summary_max_tokens_cap 16_384
  @summary_retry_tool_bytes 2_048

  @doc "Builds the tool-free model request that summarises `plan.elder`."
  @spec request(state :: State.t(), plan :: map(), system :: String.t()) :: Request.t()
  def request(state, plan, system) do
    %Request{
      model: state.compaction.summary_model || state.model,
      system: system,
      entries: Compaction.summarising(plan.elder),
      # No tools: the summariser is writing, not working, and a tool call in
      # the middle of it would be a call nobody is going to run.
      tools: [],
      params: summary_params(state),
      context: %{single_use: true},
      output_schema: nil
    }
  end

  @doc "Adjusts a summary request for its retry strategy when retrying after length exhaustion."
  @spec retry_request(request :: Request.t(), state :: State.t(), retry :: atom() | nil) ::
          Request.t()
  def retry_request(request, state, :shorter_summary) do
    target = request.params[:max_tokens] |> div(3) |> max(1) |> min(1_500)

    %{
      request
      | params: summary_retry_params(request, state),
        entries: Enum.map(request.entries, &trim_summary_result/1),
        system:
          request.system <>
            "\n\nFinish within #{target} tokens. Prioritize the user's constraints, " <>
            "completed work and next steps. Condense older details and keep any required headings."
    }
  end

  def retry_request(request, _state, _retry), do: request

  @doc "Builds the diagnostic snapshot recorded on summary failure entries."
  @spec diagnostics(state :: State.t(), request :: Request.t(), input_bytes :: non_neg_integer()) ::
          map()
  def diagnostics(state, request, input_bytes) do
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

  # A summarising request can fail three ways and all three land here: the
  # provider returned an error, it emitted one as its last event, or the task
  # running it died. An empty answer counts too — a compaction entry with no
  # summary in it would cut the conversation and replace it with nothing.
  @doc "Validates a completed summarisation result and extracts its text and usage."
  @spec outcome(state :: State.t(), result :: tuple()) ::
          {:ok, String.t(), map()} | {:error, String.t()}
  def outcome(_state, {:crashed, reason}), do: {:error, describe(reason)}

  def outcome(state, {outcome, events}) do
    case {emitted_error(events), outcome} do
      {nil, :ok} ->
        with :ok <- complete_summary(events),
             {:ok, text} <- text_or_nothing(state, summary_text(events)),
             :ok <- summary_size(state, text) do
          {:ok, text, usage(events)}
        end

      {nil, {:error, reason}} ->
        {:error, describe(reason)}

      {reason, _outcome} ->
        {:error, describe(reason)}
    end
  end

  @doc "Finds the latest usage event, defaulting to an empty map when absent."
  @spec usage(events :: list()) :: map()
  def usage(events) do
    Enum.find_value(Enum.reverse(events), %{}, fn
      {:usage, usage} when is_map(usage) -> usage
      _event -> nil
    end)
  end

  @doc "Extracts the provider failure reason from a summarisation result, if any."
  @spec failure(result :: tuple()) :: term()
  def failure({:crashed, _reason}), do: nil

  def failure({outcome, events}) do
    case {emitted_error(events), outcome} do
      {nil, {:error, reason}} -> reason
      {reason, _outcome} -> reason
    end
  end

  @doc "Builds the error entry payload for a failed or retrying summary attempt."
  @spec failure_payload(compacting :: map(), result :: tuple(), recovery :: String.t()) :: map()
  def failure_payload(compacting, result, recovery) do
    %{
      "reason" => "compaction failed",
      "request_id" => compacting.request_id,
      "trigger" => Atom.to_string(compacting.trigger),
      "summary_request" => compacting.diagnostics,
      "summary_finish_reason" => finish_reason(result),
      "recovery" => recovery
    }
  end

  @doc "Categorizes how a summary attempt ended for diagnostics and backoff."
  @spec finish_reason(result :: tuple()) :: String.t()
  def finish_reason({:crashed, _reason}), do: "crashed"

  def finish_reason({outcome, events} = result) do
    case {failure(result), outcome, List.last(events)} do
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

  @doc "Normalizes usage emitted before a failed summary attempt, or nil when absent."
  @spec error_usage(state :: State.t(), result :: tuple(), request_id :: String.t()) ::
          map() | nil
  def error_usage(_state, {:crashed, _reason}, _request_id), do: nil

  def error_usage(state, {_outcome, events}, request_id) do
    case usage(events) do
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

  defp emitted_error(events) do
    Enum.find_value(events, fn
      {:error, reason} -> reason
      _event -> nil
    end)
  end

  defp text_or_nothing(state, ""),
    do: {:error, Messages.render(state.messages, :summary_empty, [])}

  defp text_or_nothing(_state, text), do: {:ok, text}
end
