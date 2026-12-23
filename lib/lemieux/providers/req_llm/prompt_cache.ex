defmodule Lemieux.Providers.ReqLLM.PromptCache do
  @moduledoc false

  # Own the choice of reusable prefix here. ReqLLM owns serialization, including
  # signing, grouping tool results and handling the different input meters.
  alias Lemieux.ModelSpec
  alias Lemieux.Provider.Route
  alias Lemieux.Request
  alias ReqLLM.Context

  @type mode :: :auto | :provider_default | :off
  @doc "Normalizes the prompt cache mode or raises for an unsupported choice."
  @spec mode!(value :: atom() | String.t()) :: mode()
  def mode!(value) when value in [:auto, "auto"], do: :auto
  def mode!(value) when value in [:provider_default, "provider_default"], do: :provider_default
  def mode!(value) when value in [:off, "off"], do: :off

  def mode!(_value),
    do: raise(ArgumentError, "prompt_caching expects auto, provider_default or off")

  @keys ~w(prompt_cache_key openrouter_prompt_cache_key openrouter_session_id)a
  @controls @keys ++
              ~w(prompt_cache_isolation_key anthropic_prompt_cache anthropic_cache_messages anthropic_prompt_cache_ttl
    prompt_cache cache_messages prompt_cache_ttl prompt_cache_options)a
  @routing ~w(openrouter_models openrouter_provider openrouter_route openrouter_transforms openrouter_plugins)a

  # Hoist cache options before merging defaults with per-request settings.
  # A nested false must survive a request that sets unrelated provider options.
  @doc "Selects cache options appropriate to the provider."
  @spec options(options :: keyword(), provider :: atom()) :: keyword()
  def options(options, provider) do
    case Keyword.fetch(options, :provider_options) do
      {:ok, nested} when is_list(nested) or is_map(nested) ->
        {settings, remaining} = extract(nested, provider)
        ensure_consistent!(options, settings)

        options =
          if remaining in [[], %{}],
            do: Keyword.delete(options, :provider_options),
            else: Keyword.put(options, :provider_options, remaining)

        Keyword.merge(options, settings)

      _ ->
        options
    end
  end

  defp ensure_consistent!(original, extra) do
    Enum.each(extra, fn {key, value} ->
      if Keyword.has_key?(original, key) and original[key] != value,
        do: raise(ArgumentError, "conflicting prompt cache setting for #{key}")
    end)
  end

  defp extract(nested, provider) do
    {settings, remaining} =
      Enum.reduce(nested, {[], []}, fn {key, value}, {settings, remaining} ->
        cond do
          (key == provider or key == to_string(provider)) and (is_map(value) or is_list(value)) ->
            {scoped, rest} = extract(value, provider)
            ensure_consistent!(settings, scoped)
            {Keyword.merge(settings, scoped), keep_scope(key, rest, remaining)}

          field = Enum.find(@controls, &(key == &1 or key == to_string(&1))) ->
            ensure_consistent!(settings, [{field, value}])
            {Keyword.put(settings, field, value), remaining}

          true ->
            {settings, [{key, value} | remaining]}
        end
      end)

    {settings, if(is_map(nested), do: Map.new(remaining), else: Enum.reverse(remaining))}
  end

  defp keep_scope(_, rest, remaining) when rest in [[], %{}], do: remaining
  defp keep_scope(key, rest, remaining), do: [{key, rest} | remaining]

  @doc "Derives a cache policy for the request and its actual transport."
  @spec policy(
          request :: Request.t(),
          model :: LLMDB.Model.t() | nil,
          options :: keyword(),
          mode :: mode(),
          route :: Route.t() | nil,
          target :: term()
        ) :: map()
  def policy(request, model, options, mode, route, target) do
    kind = kind(request, model, options, route, target)

    single =
      request.context[:single_use] == true or
        request.context[:execution_kind] in [:auxiliary, :document, :compaction]

    auto = mode == :auto and not single
    key = if auto and options[:prompt_cache_key] != false, do: session_key(request.context)

    enabled =
      Keyword.get(options, :prompt_cache, Keyword.get(options, :anthropic_prompt_cache, auto))

    ttl =
      options[:prompt_cache_ttl] || options[:anthropic_prompt_cache_ttl] ||
        cache_value(options, :ttl)

    %{
      kind: kind,
      native_blocks: ModelSpec.provider(request.model) in ["anthropic", "google_vertex", "azure"],
      mode: mode,
      single: single,
      auto: auto,
      key: key,
      tail: Map.get(request.context, :request_local_tail, 0),
      enabled: enabled == true and mode != :off,
      ttl: ttl,
      scope:
        Keyword.take(
          options,
          [
            :base_url,
            :deployment,
            :region,
            :service_tier,
            :reasoning_effort,
            :tool_choice,
            :response_format,
            :provider_options
          ] ++ @controls ++ @routing
        )
    }
  end

  defp cache_value(options, key) do
    case options[:prompt_cache_options] do
      map when is_map(map) -> map[key] || map[to_string(key)]
      list when is_list(list) -> list[key]
      _ -> nil
    end
  end

  defp kind(request, _, _, route, _) when not is_nil(route) do
    if Route.prompt_cache_key?(route, request), do: :key, else: :route
  end

  # A transport alias or an arbitrary OpenAI-compatible server is not a
  # declaration that the endpoint accepts its upstream's optional fields.
  defp kind(request, _, _, nil, %{provider: provider})
       when provider in [:openai, :openai_codex] do
    if ModelSpec.provider(request.model) == to_string(provider), do: :key, else: :native
  end

  defp kind(request, model, options, nil, target) do
    if is_binary(target) and ModelSpec.provider(request.model) == to_string(model.provider) and
         is_nil(get_in(options, [:transport_routes, ModelSpec.provider(request.model)])) do
      direct(model, options)
    else
      :native
    end
  end

  defp direct(%{provider: :anthropic}, _), do: :claude
  defp direct(%{provider: :openai_codex}, _), do: :key

  defp direct(%{provider: :openai} = model, options) do
    with nil <- options[:base_url],
         %{cache_write: rate} when is_number(rate) and rate > 0 <- model.cost,
         {:ok, :openai_responses, _, _} <- ReqLLM.RequestPlan.openai_surface(model) do
      :responses
    else
      _ -> :key
    end
  end

  defp direct(%{provider: provider, id: id} = model, _)
       when provider in [:azure, :google_vertex, :amazon_bedrock] do
    cond do
      String.contains?(id, "claude") ->
        if provider == :azure, do: :azure_claude, else: :claude

      provider == :azure and responses?(model.extra || %{}) ->
        :key

      provider == :amazon_bedrock and
          Regex.match?(~r/^(?:us\.)?amazon\.nova-(?:lite|micro|pro)-v1:0$/, id) ->
        :nova

      true ->
        :native
    end
  end

  defp direct(%{provider: provider} = model, options)
       when provider in [:xai, :fireworks_ai, :openrouter] do
    if options[:base_url], do: :native, else: affinity(model, options)
  end

  defp direct(_, _), do: :native

  defp responses?(extra) do
    protocol =
      extra[:wire_protocol] || extra["wire_protocol"] ||
        get_in(extra, [:wire, :protocol]) || get_in(extra, ["wire", "protocol"])

    protocol in ["openai_responses", "openai_codex_responses"]
  end

  defp affinity(%{provider: :xai}, _), do: :grok
  defp affinity(%{provider: :fireworks_ai}, _), do: :key

  defp affinity(%{provider: :openrouter, id: id, cost: cost}, options) do
    if Enum.any?(@routing, &Keyword.has_key?(options, &1)) or
         options[:provider_options] not in [nil, [], %{}] or String.contains?(id, ":"),
       do: :native,
       else: router(id, cost || %{})
  end

  defp router(id, cost) do
    cond do
      String.starts_with?(id, "anthropic/claude-") and
          is_number(Map.get(cost, :cache_write)) ->
        :router_claude

      String.starts_with?(id, "openai/") and is_number(Map.get(cost, :cache_read)) ->
        :router_key

      true ->
        :router
    end
  end

  # Preserve the established routing key across upgrades and resume. Children
  # have their own prompts and tools, so never fall back to the root agent.
  defp session_key(context) do
    case context[:agent_id] || context[:session_id] do
      id when is_binary(id) and id != "" -> "lemieux-" <> binary_part(hash(id), 0, 32)
      _ -> nil
    end
  end

  @doc "Applies cache settings to the context and request options together."
  @spec apply_policy(policy :: map(), context :: Context.t(), options :: keyword()) ::
          {Context.t(), keyword()}
  def apply_policy(policy, ctx, options) do
    options = affinity_options(policy, options)

    options =
      Keyword.reject(options, fn {key, value} ->
        (key in @keys and value == false) or
          (policy.mode == :off and key in @controls and key != :prompt_cache_isolation_key)
      end)

    checkpoints(policy, ctx, options)
  end

  defp affinity_options(%{key: nil}, options), do: options

  defp affinity_options(%{kind: kind, key: key}, options) when kind in [:key, :responses],
    do: Keyword.put_new(options, :prompt_cache_key, key)

  defp affinity_options(%{kind: kind, key: key}, options)
       when kind in [:router, :router_key, :router_claude] do
    options = Keyword.put_new(options, :openrouter_session_id, key)

    if kind == :router_key,
      do: Keyword.put_new(options, :openrouter_prompt_cache_key, key),
      else: options
  end

  defp affinity_options(%{kind: :grok, key: key}, options) do
    http = options[:req_http_options] || []
    headers = http[:headers] || []

    if Enum.any?(headers, fn {name, _} -> String.downcase(to_string(name)) == "x-grok-conv-id" end) do
      options
    else
      Keyword.put(
        options,
        :req_http_options,
        Keyword.put(http, :headers, [{"x-grok-conv-id", key} | Enum.to_list(headers)])
      )
    end
  end

  defp affinity_options(_, options), do: options

  defp checkpoints(%{kind: :responses} = policy, ctx, options) do
    cond do
      options[:prompt_cache_options] || policy.mode == :provider_default -> {ctx, options}
      not policy.auto -> {ctx, Keyword.put(options, :prompt_cache_options, %{mode: "explicit"})}
      policy.tail > 0 -> explicit_boundary(ctx, options, -1 - policy.tail)
      true -> {ctx, options}
    end
  end

  defp checkpoints(%{auto: true, enabled: true, kind: kind} = policy, ctx, options)
       when kind in [:claude, :azure_claude, :nova, :router_claude] do
    {flag, offset} =
      if kind == :nova,
        do: {:prompt_cache, :cache_messages},
        else: {:anthropic_prompt_cache, :anthropic_cache_messages}

    options =
      if kind == :router_claude or Keyword.has_key?(options, :prompt_cache),
        do: options,
        else: Keyword.put_new(options, flag, true)

    index = -1 - policy.tail
    current = Enum.at(ctx.messages, index)

    cond do
      Keyword.has_key?(options, :cache_messages) or
          Keyword.has_key?(options, :anthropic_cache_messages) ->
        {ctx, options}

      not match?(%{role: role} when role in [:user, :tool], current) ->
        {ctx, options}

      true ->
        {ctx, options} = previous(ctx, options, index, policy)

        if kind in [:router_claude, :azure_claude],
          do: mark(ctx, options, index, index, policy),
          else: {ctx, Keyword.put(options, offset, index)}
    end
  end

  defp checkpoints(_, ctx, options), do: {ctx, options}

  # Explicit Responses mode without a valid marker disables all writes.
  defp explicit_boundary(ctx, options, index) do
    with %{role: :user, content: parts} <- Enum.at(ctx.messages, index),
         %{type: :text} <- List.last(parts) do
      mode = %{mode: "explicit"}

      marked =
        ctx.messages
        |> Enum.reverse()
        |> Stream.drop(-1 - index)
        |> Stream.with_index()
        |> Stream.filter(fn {message, _} -> text_boundary?(message) end)
        |> Enum.take(4)
        |> Enum.reduce(ctx, fn {_, offset}, acc ->
          annotate(acc, index - offset, :prompt_cache_breakpoint, mode)
        end)

      {marked, Keyword.put(options, :prompt_cache_options, mode)}
    else
      _ -> {ctx, options}
    end
  end

  # Explicit mode only looks up boundaries explicitly present on this
  # request. Moving the marker on every turn charged another full write
  # on GPT-5.6 Luna. Replay recent endpoints within the four-write limit.
  defp text_boundary?(%{role: :user, content: parts}),
    do: match?(%{type: :text}, List.last(parts))

  defp text_boundary?(_), do: false

  # Claude only searches twenty blocks including the current marker. Keep a
  # fourth checkpoint on the prior endpoint across large parallel tool waves.
  defp previous(ctx, options, index, %{kind: kind} = policy)
       when kind in [:claude, :azure_claude, :router_claude] do
    suffix = ctx.messages |> Enum.reverse() |> Enum.drop(-1 - index)
    {results, rest} = Enum.split_while(suffix, &(&1.role == :tool))

    case rest do
      [%{role: :assistant} = answer, _prior | _] ->
        blocks = length(results) + length(answer.tool_calls || []) + length(answer.content || [])

        if blocks >= 20,
          do: mark(ctx, options, index - length(results) - 1, index - 2, policy),
          else: {ctx, options}

      _ ->
        {ctx, options}
    end
  end

  defp previous(ctx, options, _, _), do: {ctx, options}

  defp mark(ctx, options, index, wire_index, policy) do
    control =
      if policy.ttl == "1h", do: %{type: "ephemeral", ttl: "1h"}, else: %{type: "ephemeral"}

    case Enum.at(ctx.messages, index) do
      %{role: :user, content: [_ | _]} ->
        {annotate(ctx, index, :cache_control, control), options}

      %{role: :tool} when policy.native_blocks ->
        {ctx, tool_checkpoint(options, wire_index, control)}

      _ ->
        {ctx, options}
    end
  end

  # ReqLLM 1.32 consumes tool metadata before it groups results. Converting a
  # result to a marked user part would leave an unresolved call. Use its
  # streaming hook only for otherwise unreachable outer tool_result blocks
  # on unsigned Messages requests. Never touch Bedrock's signed body.
  defp tool_checkpoint(options, index, control) do
    next = Keyword.get(options, :on_finch_request, &Function.identity/1)

    Keyword.put(options, :on_finch_request, fn request ->
      next.(mark_result(request, index, control))
    end)
  end

  defp mark_result(%{body: bytes, headers: headers} = req, index, control)
       when is_binary(bytes) do
    with false <-
           Enum.any?(headers, fn {key, _} ->
             String.downcase(key) in ["content-encoding", "content-length", "x-amz-date"]
           end),
         {:ok, %{"messages" => messages} = body} when is_list(messages) <- JSON.decode(bytes),
         %{"role" => "user", "content" => parts} = message when is_list(parts) <-
           Enum.at(messages, index),
         %{"type" => "tool_result"} = result <- List.last(parts) do
      marked = List.replace_at(parts, -1, Map.put_new(result, "cache_control", control))
      messages = List.replace_at(messages, index, %{message | "content" => marked})
      %{req | body: JSON.encode!(%{body | "messages" => messages})}
    else
      _ -> req
    end
  end

  defp mark_result(req, _, _), do: req

  defp annotate(ctx, index, key, value) do
    messages =
      List.update_at(ctx.messages, index, fn msg ->
        parts =
          List.update_at(msg.content, -1, fn part ->
            %{part | metadata: Map.put_new(part.metadata, key, value)}
          end)

        %{msg | content: parts}
      end)

    %{ctx | messages: messages}
  end

  @doc "Checks whether the policy allows cache writes."
  @spec writes?(policy :: map()) :: boolean()
  def writes?(%{kind: :responses} = policy) do
    policy.mode != :off and (policy.auto or policy.mode == :provider_default) and
      cache_value(policy.scope, :mode) != "explicit"
  end

  def writes?(%{kind: kind, enabled: enabled})
      when kind in [:claude, :azure_claude, :router_claude, :nova], do: enabled

  def writes?(_), do: false

  @doc "Builds a receipt describing the request's cache policy."
  @spec receipt(policy :: map(), request :: Request.t()) :: map()
  def receipt(policy, request) do
    %{
      "mode" => to_string(policy.mode),
      "strategy" => to_string(policy.kind),
      "single_use" => policy.single,
      "local_tail" => policy.tail,
      "prefix_sha256" => digest(policy, Request.reusable_prefix(request))
    }
  end

  @doc "Computes the identity used to compare prompt cache decisions."
  @spec digest(policy :: map(), request :: Request.t()) :: String.t()
  def digest(policy, request) do
    {request.model, request.output_schema, policy.kind, Enum.sort(policy.scope), policy.mode,
     Request.input(request)}
    |> :erlang.term_to_iovec([:deterministic])
    |> hash()
  end

  defp hash(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
