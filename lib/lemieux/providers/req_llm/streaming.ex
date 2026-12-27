defmodule Lemieux.Providers.ReqLLM.Streaming do
  @moduledoc false

  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Provider.Interrupted
  alias Lemieux.Provider.Priority
  alias Lemieux.Provider.Route
  alias Lemieux.Providers.OllamaWindow
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.Providers.ReqLLM.CodexObject
  alias Lemieux.Providers.ReqLLM.Connection
  alias Lemieux.Providers.ReqLLM.History
  alias Lemieux.Providers.ReqLLM.Pricing
  alias Lemieux.Providers.ReqLLM.PromptCache
  alias Lemieux.Providers.ReqLLM.ResponseMetadata
  alias Lemieux.Providers.ReqLLM.State
  alias Lemieux.Providers.ReqLLM.Wire
  alias Lemieux.Request
  alias Lemieux.Tool
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.StreamResponse

  # Every name a request's generated-token limit goes by.
  @output_limits [:max_tokens, :max_completion_tokens, :max_output_tokens]

  # `req_llm` prices the usage it reports from the same tariff and leaves the
  # cost out (`pricing.status` `"unknown"`) when it cannot resolve it. A direct
  # request's usage goes through `Adapter.price_at_list_rates/2` on its way out, for
  # the reason the estimate does: a session that cannot price what it just
  # spent has unknown spend, and the gate stops it before the next request.
  # Every routed request is left exactly as reported; a gateway owns its own
  # tariff.
  defp price_usage(emit, request, nil, policy, model, options) do
    fn
      {:usage, usage} ->
        accounted =
          usage
          |> Adapter.account_usage(request.model)
          |> Pricing.cache_savings(model, options)
          |> Map.put("prompt_cache", PromptCache.receipt(policy, request))

        emit.({:usage, accounted})

      event ->
        emit.(event)
    end
  end

  defp price_usage(emit, _request, _route, _policy, _model, _options), do: emit

  @doc "Prepares a direct model request and streams its answer to the session."
  @spec stream(
          request :: Request.t(),
          model :: LLMDB.Model.t(),
          provider_options :: keyword(),
          emit :: Lemieux.Provider.emit(),
          state :: State.t()
        ) :: :ok | {:error, term()}
  def stream(request, model, provider_options, emit, %State{} = state) do
    options =
      provider_options
      |> PromptCache.options(model.provider)
      |> Keyword.merge(PromptCache.options(request.params, model.provider))
      |> put_local_max_tokens(model, state.local_max_tokens)
      |> wait_for_local_model(model, state.local_idle_timeout)
      |> put_pricing_context(request)
      |> Keyword.put(:transport_routes, Keyword.get(provider_options, :transport_routes, %{}))
      |> put_tools(request.tools)

    with {:ok, {target, options}} <- Adapter.request_target(request.model, options) do
      stream_at(
        request,
        target,
        options,
        emit,
        state,
        model,
        served_window(state, model, provider_options)
      )
    end
  end

  # Only a model the person's own daemon serves: the adapter moduledoc says why every
  # other model is left to its server. A limit already set wins, and so does
  # one the catalog publishes, which `req_llm` would send itself.
  defp put_local_max_tokens(options, %{provider: :ollama} = model, cap) when is_integer(cap) do
    if Wire.local_daemon?(options) and not output_limited?(options) and
         not published_limit?(model),
       do: Keyword.put(options, :max_tokens, cap),
       else: options
  end

  defp put_local_max_tokens(options, _model, _cap), do: options

  # Where `req_llm` itself looks before applying a catalog limit: the request
  # options, or the provider options in either key form.
  defp output_limited?(options) do
    nested = Keyword.get(options, :provider_options)
    Enum.any?(@output_limits, &(Keyword.has_key?(options, &1) or nested_limit?(nested, &1)))
  end

  defp nested_limit?(nested, key) when is_list(nested),
    do: Keyword.keyword?(nested) and Keyword.has_key?(nested, key)

  defp nested_limit?(nested, key) when is_map(nested),
    do: Map.has_key?(nested, key) or Map.has_key?(nested, Atom.to_string(key))

  defp nested_limit?(_nested, _key), do: false

  defp published_limit?(model) do
    case get_in(model.limits || %{}, [:output]) do
      limit when is_integer(limit) and limit > 0 -> true
      _unpublished -> false
    end
  end

  # Raised, never lowered: a host that allows a longer silence keeps it.
  # `:stream_idle_timeout` may come from the application environment instead
  # of an option, and `req_llm` would read it there.
  defp wait_for_local_model(options, %{provider: :ollama}, wait) when is_integer(wait) do
    if Wire.local_daemon?(options) do
      idle =
        Keyword.get_lazy(options, :stream_idle_timeout, fn ->
          Application.get_env(:req_llm, :stream_idle_timeout)
        end)

      options
      |> at_least(:receive_timeout, Keyword.get(options, :receive_timeout), wait)
      |> at_least(:stream_idle_timeout, idle, wait)
    else
      options
    end
  end

  defp wait_for_local_model(options, _model, _wait), do: options

  defp at_least(options, key, current, wait) when is_integer(current) and current < wait,
    do: Keyword.put(options, key, wait)

  defp at_least(options, _key, _current, _wait), do: options

  # Asked after the answer, when this request has loaded the model the way
  # every later request will find it: a `/v1` request carries no window, so
  # it gets the daemon's own, whatever another client loaded the model with.
  defp served_window(%State{ollama_window: true}, %{provider: :ollama} = model, options) do
    if Wire.local_daemon?(options) do
      url = Wire.daemon_url(model, options)
      id = Wire.wire_id(model)
      fn -> OllamaWindow.loaded(url, id) end
    end
  end

  defp served_window(_state, _model, _options), do: nil

  defp report_served_window(nil, _emit), do: :ok

  defp report_served_window(lookup, emit) do
    case lookup.() do
      window when is_integer(window) and window > 0 -> emit.({:context_window, window})
      _unknown -> :ok
    end
  end

  # stream_object/4 prepares a Req request before stripping stream-only
  # options in ReqLLM 1.26; adding pricing_context there raises an unknown
  # option error. Direct text calls accept this default; routes own theirs.
  defp put_pricing_context(options, %Request{output_schema: nil}),
    do: Keyword.put_new(options, :pricing_context, Pricing.pricing_context([]))

  defp put_pricing_context(options, %Request{}), do: options

  @doc "Streams a routed request with the transport options selected by its gateway."
  @spec routed(
          request :: Request.t(),
          target :: ReqLLM.model_input(),
          options :: keyword(),
          emit :: Lemieux.Provider.emit(),
          state :: State.t()
        ) :: :ok | {:error, term()}
  def routed(request, target, options, emit, state) do
    options =
      options |> Priority.clear() |> Connection.request_options() |> put_tools(request.tools)

    stream_at(request, target, options, emit, state, nil)
  end

  # `route` is nil on the direct path; the route hooks are identity for it.
  # `served`, also direct-only, asks what window the answer was served with.
  defp stream_at(request, target, options, emit, state, model, served \\ nil) do
    reference = make_ref()

    try do
      do_stream_at(request, target, options, emit, state, model, served, reference)
    after
      drain_receipt(reference)
    end
  end

  defp do_stream_at(request, target, options, emit, state, model, served, reference) do
    route = state.route
    ctx = History.context(%{request | params: options}, target)
    policy = PromptCache.policy(request, model, options, state.prompt_caching, route, target)
    {ctx, options} = PromptCache.apply_policy(policy, ctx, options)
    emit = price_usage(emit, request, route, policy, model, options)
    # Private to this request: a route's own stream bookkeeping uses another
    # reference, and must never receive these messages as its own.
    facts = make_ref()

    {outcome, metadata, stream_ref} =
      case stream_response(request, target, options, ctx) do
        {:ok, response} ->
          {result, metadata} =
            ResponseMetadata.capture(
              response,
              state.response_metadata,
              &process(&1, emit, route, facts, reference)
            )

          {result, metadata, reference}

        {:error, reason} ->
          {{:error, Route.request_error(route, reason)}, %{}, nil}
      end

    # Drained either way, so nothing is left in a caller's mailbox. A route owns
    # the shape of the stream it relays — a gateway may re-frame it — so only a
    # request this adapter sent directly is judged by it.
    observed = stream_facts(facts)
    stream = if is_nil(route), do: observed, else: :routed
    emit.(ResponseMetadata.event(request, metadata, outcome, state.response_metadata))

    with {:ok, result} <- outcome,
         :ok <- judged_complete(result, stream, target, emit),
         {:ok, result} <- structured_response(request, result, emit),
         :ok <- check_answered(result, request.model) do
      Enum.each(calls(result.message, request.tools), &emit.({:tool_call, &1}))

      message =
        route
        |> Route.annotate_message(payload(result.message), result)
        |> confirm_access(result, target, route)
        |> preserve_replay(result.message, request.model, options)

      emit.({:message, message})
      if result.usage, do: emit.({:usage, json(result.usage)})
      report_served_window(served, emit)
      emit.({:done, result.finish_reason || :stop})
      if stream_ref, do: Route.after_stream(route, request, stream_ref)
      :ok
    else
      {:error, error} ->
        {:error,
         error
         |> stream_error(stream, target)
         |> ProviderError.recognize_overflow(Wire.wire_provider(target))}
    end
  end

  defp drain_receipt(reference) do
    receive do
      {^reference, :receipt, _receipt} -> drain_receipt(reference)
    after
      0 -> :ok
    end
  end

  defp preserve_replay(payload, message, "openai:" <> _ = model, options) do
    with true <- Wire.persistent?(options),
         %{provider: :openai, items: [_ | _] = items} <- message.metadata[:responses_replay] do
      Map.put(payload, "responses_replay", %{"model" => model, "items" => json(items)})
    else
      _ -> payload
    end
  end

  defp preserve_replay(payload, _message, _model, _options), do: payload

  defp confirm_access(message, result, target, nil) do
    # Only the final Responses object supplies explicit confirmation.
    with "completed" <- get_in(result.provider_meta || %{}, ["status"]),
         program when program in ["standard", "daybreak_blue", "daybreak_red"] <-
           get_in(result.provider_meta, ["access_programs", "cyber"]),
         {:ok, %{provider: :openai} = model} <- ReqLLM.model(target),
         {:ok, :openai_responses, _, _} <- ReqLLM.RequestPlan.openai_surface(model) do
      Map.put(message, "confirmed_access_program", program)
    else
      _other -> message
    end
  end

  defp confirm_access(message, _result, _target, _route), do: message

  # ReqLLM reports an OpenAI-compatible server's error event — sent inside a
  # `200` stream, mid-answer — as the bare sentence, which classified as
  # `:other` and was never retried. `process/4` saw the event itself, so the
  # sentence is known to be the provider breaking off, not an untyped mystery.
  defp stream_error(detail, %{error: detail} = stream, target) when is_binary(detail),
    do: %Interrupted{
      provider: Wire.wire_provider(target),
      finish_reason: :error,
      detail: detail,
      code: Map.get(stream, :code)
    }

  defp stream_error(error, _stream, _target), do: error

  defp judged_complete(_result, :routed, _target, _emit), do: :ok

  defp judged_complete(result, stream, target, emit),
    do: check_complete(result, stream, target, emit)

  # What the stream said about itself while it ran: whether the provider sent
  # the terminal marker a finished answer carries, and the sentence and code of
  # an error it reported inside a successful response. The code is what tells
  # a policy refusal (`cyber_policy`) or an overflow from the provider breaking
  # off (#32). Gathered from the process's own mailbox, where `process/4` left
  # them.
  defp stream_facts(facts, acc \\ %{terminal?: false, error: nil, code: nil}) do
    receive do
      {^facts, :terminal} ->
        stream_facts(facts, %{acc | terminal?: true})

      {^facts, :error, detail, code} ->
        stream_facts(facts, %{acc | error: acc.error || detail, code: acc.code || code})
    after
      0 -> acc
    end
  end

  @doc "Checks for an interrupted stream and preserves any usable partial response."
  @spec check_complete(
          result :: map(),
          stream :: %{
            required(:terminal?) => boolean(),
            required(:error) => String.t() | nil,
            optional(:code) => String.t() | nil
          },
          target :: ReqLLM.model_input(),
          emit :: Lemieux.Provider.emit()
        ) :: :ok | {:error, Interrupted.t()}
  def check_complete(result, stream, target, emit) do
    case interruption(result, stream, target) do
      nil ->
        :ok

      interrupted ->
        keep_partial(result, emit)
        {:error, interrupted}
    end
  end

  defp interruption(%{finish_reason: :error}, stream, target),
    do: %Interrupted{
      provider: Wire.wire_provider(target),
      finish_reason: :error,
      detail: stream.error,
      code: Map.get(stream, :code)
    }

  defp interruption(result, %{error: detail} = stream, target) when is_binary(detail),
    do: %Interrupted{
      provider: Wire.wire_provider(target),
      finish_reason: Map.get(result, :finish_reason),
      detail: detail,
      code: Map.get(stream, :code)
    }

  # ReqLLM calls a stream that ended without its terminal event `:incomplete`.
  # For Claude that indicates a cut stream. Elsewhere it is left to
  # `check_answered/2`, which turns an empty `:incomplete` into an
  # `{:unanswered, model, finish}` failure that `Lemieux.Provider.Error`
  # files, like this one, under `:server`.
  defp interruption(%{finish_reason: finish}, %{terminal?: false}, target)
       when finish in [nil, :unknown, :incomplete] do
    if Wire.claude_wire?(target),
      do: %Interrupted{provider: Wire.wire_provider(target), finish_reason: finish}
  end

  defp interruption(_result, _stream, _target), do: nil

  defp keep_partial(result, emit) do
    case partial_payload(result) do
      nil -> :ok
      payload -> emit.({:message, Map.put(payload, "partial", true)})
    end

    if Map.get(result, :usage), do: emit.({:usage, json(result.usage)})
    :ok
  end

  defp partial_payload(%{message: %Message{} = message}) do
    payload = payload(message)
    if payload["content"] != [] or Map.has_key?(payload, "reasoning_details"), do: payload
  end

  defp partial_payload(_result), do: nil

  defp stream_response(%Request{output_schema: nil}, target, options, ctx),
    do: ReqLLM.stream_text(target, ctx, options)

  defp stream_response(%Request{} = request, target, options, ctx) do
    case ReqLLM.model(target) do
      {:ok, %{provider: :openai_codex} = model} ->
        CodexObject.stream(
          model,
          ctx,
          request.output_schema,
          options
        )

      _other ->
        ReqLLM.stream_object(target, ctx, request.output_schema, options)
    end
  end

  defp structured_response(%Request{output_schema: nil}, result, _emit), do: {:ok, result}

  defp structured_response(request, result, emit) do
    # ReqLLM's tool-based object mode retains a synthetic structured_output
    # call in the complete message. It is the requested answer, not a harness
    # tool: dispatching it produced an unavailable-tool error and spent the
    # research pipeline's only turn. Validate through ReqLLM before converting
    # it to the same JSON content its native object mode already supplies.
    structured_call(calls(result.message), request.output_schema, result, emit)
  end

  defp structured_call(
         [%{name: "structured_output", argument_error: reason}],
         _schema,
         _result,
         _emit
       ),
       do: {:error, {:invalid_structured_output, reason}}

  defp structured_call([%{name: "structured_output", arguments: object}], schema, result, emit) do
    with {:ok, _validated} <- ReqLLM.Schema.validate(object, ReqLLM.Schema.to_json(schema)) do
      text = JSON.encode!(object)
      thinking = Enum.filter(result.message.content, &(&1.type == :thinking))

      message = %{
        result.message
        | content: thinking ++ [ContentPart.text(text)],
          tool_calls: []
      }

      finish = if result.finish_reason == :tool_calls, do: :stop, else: result.finish_reason
      emit.({:text_delta, text})
      {:ok, %{result | message: message, object: object, finish_reason: finish}}
    end
  end

  defp structured_call(_calls, _schema, result, _emit), do: {:ok, result}

  @doc "Rejects a completed response with no answer or tool call."
  @spec check_answered(result :: map(), model :: String.t()) ::
          :ok | {:error, {:unanswered, String.t(), term()}}
  def check_answered(result, model) do
    if answered?(result), do: :ok, else: {:error, unanswered(result, model)}
  end

  defp answered?(%{message: %Message{} = message} = result) do
    content?(message) or calls(message) != [] or result.finish_reason in [:stop, :end_turn, nil]
  end

  defp answered?(_result), do: true

  defp content?(%Message{content: content}) when is_list(content) do
    Enum.any?(content, &content_part?/1)
  end

  defp content?(_message), do: false

  defp content_part?(%{type: :object, object: object}) when is_map(object), do: true
  defp content_part?(%{text: text}) when is_binary(text), do: text != ""
  defp content_part?(_part), do: false

  defp unanswered(result, model) do
    {:unanswered, model, result.finish_reason}
  end

  defp put_tools(options, []), do: options
  defp put_tools(options, tools), do: Keyword.put(options, :tools, Enum.map(tools, &tool/1))

  defp tool(tool) do
    ReqLLM.Tool.new!(
      name: Tool.name(tool),
      description: Tool.description(tool),
      parameter_schema: Tool.schema(tool),
      # req_llm can execute tools itself; lemieux does not let it. Execution goes
      # through `Lemieux.Tools.run/4`, which is where hooks, the transcript entry and
      # the crash handling live. The callback exists because the struct requires one,
      # and reaching it means something bypassed the loop.
      callback: fn _args ->
        raise "lemieux executes its own tools; req_llm should never call this"
      end
    )
  end

  defp calls(%Message{tool_calls: tool_calls}) when is_list(tool_calls) do
    tool_calls
    |> Enum.reject(&ReqLLM.ToolCall.builtin?/1)
    |> Enum.map(fn call ->
      arguments = call.function[:arguments] || call.function["arguments"]

      %{
        id: call.id,
        name: call.function[:name] || call.function["name"],
        arguments: normalized_arguments(arguments)
      }
      |> put_argument_error(arguments)
      |> put_lost_arguments(call)
    end)
  end

  defp calls(_message), do: []

  # Models fill optional parameters they mean to leave out with `null` or `""`:
  # `bash` handed a command beside `task_id: null` refused it as asking for two
  # things at once. A declared, optional property set to either is dropped
  # here, once, for every tool, rather than each tool learning to ignore it.
  # Required properties are left alone — `""` is a real value for `edit`'s `new`
  # — and so are properties the schema does not declare, which the tool itself
  # should refuse rather than have silently disappear.
  defp calls(message, tools) do
    optional = optional_properties(tools)
    message |> calls() |> Enum.map(&without_absent(&1, Map.get(optional, &1.name)))
  end

  defp without_absent(call, nil), do: call

  defp without_absent(%{arguments: arguments} = call, optional) do
    kept =
      Map.reject(arguments, fn {key, value} ->
        value in [nil, ""] and MapSet.member?(optional, key)
      end)

    %{call | arguments: kept}
  end

  defp optional_properties(tools) do
    Map.new(tools, &{Tool.name(&1), optional_keys(Tool.schema(&1))})
  end

  defp optional_keys(schema) when is_map(schema) do
    case Map.get(schema, "properties") || Map.get(schema, :properties) do
      properties when is_map(properties) ->
        required = Map.get(schema, "required") || Map.get(schema, :required) || []

        properties
        |> Map.keys()
        |> MapSet.new(&to_string/1)
        |> MapSet.difference(MapSet.new(List.wrap(required), &to_string/1))

      _none ->
        MapSet.new()
    end
  end

  @doc "Decodes an argument object and rejects malformed or non-object JSON."
  @spec decode_arguments(arguments :: term()) :: {:ok, map()} | {:error, term()}
  def decode_arguments(arguments) when is_map(arguments), do: {:ok, arguments}

  def decode_arguments(json) when is_binary(json) do
    case JSON.decode(json) do
      {:ok, arguments} when is_map(arguments) -> {:ok, arguments}
      {:ok, other} -> {:error, {:expected_object, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  def decode_arguments(other), do: {:error, {:expected_object, other}}

  defp normalized_arguments(arguments) do
    case decode_arguments(arguments) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> %{}
    end
  end

  defp put_argument_error(call, arguments) do
    case decode_arguments(arguments) do
      {:ok, _decoded} -> call
      {:error, reason} -> Map.put(call, :argument_error, reason)
    end
  end

  # ReqLLM decodes streamed argument fragments itself. When they do not
  # decode (a call the output limit cut off mid-string), it logs `args_lost`,
  # marks the call's metadata and hands the call over with its empty default
  # arguments, which decode perfectly well. Read only as arguments, that was
  # a `write` with no path and no content, run as though the model had sent
  # it; the mark is what says the call never arrived whole.
  defp put_lost_arguments(entry, call) do
    case ReqLLM.ToolCall.metadata(call) do
      %{error: {:args_lost, reason}} -> Map.put_new(entry, :argument_error, {:args_lost, reason})
      _whole -> entry
    end
  end

  defp process(response, emit, route, facts, reference) do
    response = Route.observe_stream(route, response, reference)

    result =
      StreamResponse.process_stream(response,
        on_result: &emit.({:text_delta, &1}),
        on_thinking: &emit.({:thinking_delta, &1}),
        # A tool call's name arrives when the provider opens it and its arguments arrive
        # as `tool_call_args` fragments on meta chunks. Neither is the call — `calls/1`
        # reads the assembled message for that — but together they are the only sign of
        # life while a model writes a long file.
        on_tool_call: &emit.({:tool_call_delta, call_opened(&1)}),
        on_meta: fn chunk ->
          note_stream_fact(chunk, facts)
          emit_argument_fragment(chunk, emit)
        end
      )

    Route.finish_stream(route, result, reference)
  end

  # Callbacks run in this process while it consumes the stream, so what they
  # notice is sent to the process itself and read back, in order, once the
  # stream is over — the same way `Lemieux.Session` drains a summary.
  defp note_stream_fact(%{metadata: metadata}, facts) when is_map(metadata) do
    if (metadata[:terminal?] || metadata["terminal?"]) == true,
      do: send(self(), {facts, :terminal})

    case metadata[:error] || metadata["error"] do
      detail when is_binary(detail) and detail != "" ->
        send(self(), {facts, :error, detail, error_code(metadata)})

      _none ->
        :ok
    end
  end

  defp note_stream_fact(_chunk, _facts), do: :ok

  defp error_code(metadata) do
    case metadata[:error_code] || metadata["error_code"] do
      code when is_binary(code) and code != "" -> code
      code when is_integer(code) -> Integer.to_string(code)
      _none -> nil
    end
  end

  defp call_opened(chunk) do
    index = chunk.metadata[:index] || chunk.metadata["index"]
    delta = %{name: chunk.name}
    if is_integer(index), do: Map.put(delta, :index, index), else: delta
  end

  defp emit_argument_fragment(%{metadata: %{tool_call_args: %{fragment: fragment} = args}}, emit)
       when is_binary(fragment) and fragment != "" do
    delta = %{fragment: fragment}
    index = args[:index]

    emit.(
      {:tool_call_delta, if(is_integer(index), do: Map.put(delta, :index, index), else: delta)}
    )
  end

  defp emit_argument_fragment(_chunk, _emit), do: :ok

  defp payload(%Message{content: content} = message) when is_list(content) do
    parts = %{"content" => Enum.flat_map(content, &part/1)}

    case message.reasoning_details do
      details when is_list(details) and details != [] ->
        Map.put(parts, "reasoning_details", json(details))

      _absent ->
        parts
    end
  end

  defp payload(_message), do: %{"content" => []}

  defp part(%ContentPart{type: :text, text: text}) when is_binary(text) do
    [%{"type" => "text", "text" => text}]
  end

  defp part(%ContentPart{type: :thinking, text: text}) when is_binary(text) do
    [%{"type" => "thinking", "text" => text}]
  end

  # ReqLLM 1.21 materializes complete JSON text as an object part, even for
  # stream_text. Dropping it erased valid public advice when the final message
  # replaced the streamed deltas. Serialize the public object at our boundary;
  # never substitute reasoning or relax the guide's semantic validation.
  defp part(%{type: :object, object: object}) when is_map(object) do
    [%{"type" => "text", "text" => JSON.encode!(object)}]
  end

  defp part(_other), do: []

  # req_llm speaks in atom-keyed maps; entries are JSON all the way down (see
  # `Lemieux.Entry`), so everything crossing this boundary is converted rather
  # than trusted to survive a round trip through a file.
  @doc "Converts provider structs, map keys and atom values for the transcript."
  @spec json(value :: term()) :: term()
  def json(value) when is_struct(value), do: value |> Map.from_struct() |> json()

  def json(value) when is_map(value) do
    Map.new(value, fn {key, inner} -> {to_string(key), json(inner)} end)
  end

  def json(value) when is_list(value), do: Enum.map(value, &json/1)

  def json(value) when is_atom(value) and not is_boolean(value) and not is_nil(value) do
    to_string(value)
  end

  def json(value), do: value
end
