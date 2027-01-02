defmodule Lemieux.Extensions.Continuity.Planner do
  @moduledoc false

  alias Lemieux.Extensions.{AgentMemory, Retrieval, SourceMemory}
  alias Lemieux.Extensions.AgentMemory.Tool

  alias Lemieux.Extensions.Continuity.{
    Delivery,
    EpisodeReader,
    LocalFocus,
    ProjectFocus,
    Redaction
  }

  alias Lemieux.Extensions.SourceMemory.Capture
  alias Lemieux.Memory
  alias Lemieux.Request
  alias Lemieux.Session

  @namespace "continuity.recall"

  @doc "Prepares a request using only the continuity evidence allowed by the policy."
  @spec prepare(request :: Request.t(), context :: map(), policy :: map()) ::
          {:ok, Request.t()} | {:deny, String.t()}
  def prepare(request, ctx, policy) do
    with {:ok, prepared} <- plan(request, ctx, policy) do
      {:ok, Delivery.confirm(prepared, ctx, policy)}
    end
  end

  defp plan(request, ctx, policy) do
    request = Redaction.audit(request)
    agent = policy.agent_memory

    {request, agent} =
      if agent && AgentMemory.withdrawn?(agent.tool) do
        {%{request | tools: request.tools -- EpisodeReader.tools(policy)},
         %{agent | automatic: false}}
      else
        {request, agent}
      end

    cond do
      Retrieval.ordinary_turn?(ctx) ->
        ordinary(request, ctx, %{policy | agent_memory: agent})

      registered?(ctx, policy) ->
        with {:ok, prepared} <- recall(request, ctx, policy, false),
             do: hide_tools(prepared, policy)

      policy.required and is_nil(ctx.aside) and ctx.session_id == ctx.root_session_id ->
        {:deny, "required memory unavailable for this input"}

      true ->
        hide_tools(request, policy)
    end
  end

  defp ordinary(request, ctx, %{agent_memory: agent} = policy) do
    {request, restricted?} = AgentMemory.prepare_tool(request, ctx, agent && agent.tool)
    # Abstain before binding a grant. Explicit batches and real denials
    # still go through normal authorization and keep their diagnostics.
    skip? = restricted? and policy.focus == :local and policy.keys == []
    recall(request, ctx, policy, skip?)
  end

  defp hide_tools(request, policy) do
    tools = request.tools -- EpisodeReader.tools(policy)
    agent = policy.agent_memory
    {:ok, %{request | tools: if(agent, do: List.delete(tools, agent.tool), else: tools)}}
  end

  defp registered?(
         %{
           session_id: id,
           root_session_id: id,
           aside: nil,
           current_input: %{source: :extension_injected, transformed?: false}
         },
         %{episodes: %{trigger: trigger}, keys: []}
       )
       when is_function(trigger, 2), do: true

  defp registered?(_, _), do: false

  defp recall(request, _ctx, %{keys: [], focus: nil, episodes: nil}, _skip?), do: {:ok, request}

  defp recall(request, _ctx, %{keys: [], focus: nil, episodes: %{mode: :tool}}, _skip?),
    do: {:ok, request}

  defp recall(request, ctx, policy, restricted?) do
    # Extract authored text in the preparation task, before crossing the
    # bounded worker's heap. Neither the request nor original_entry? may
    # become part of a selector/authorizer closure.
    query =
      if restricted? or follow_up?(request.entries, policy),
        do: :skip,
        else: query(request.entries, ctx, policy)

    episodes = episode_path(request, policy)

    # Match the effective per-wave scopes that the tool hooks will see
    # at dispatch. Authorization against the session catalog alone would
    # miss restrictions contributed by a request hook.
    ctx = Map.put(ctx, :tool_scopes, Map.get(request.context, :tool_scopes, %{}))

    visible =
      for e <- request.entries, e.type in [:user, :tool_result], into: MapSet.new(), do: e.id

    agent = policy.agent_memory

    offered = is_nil(agent) or agent.context_only or agent.tool in request.tools

    lookup = lookup(policy, ctx.session, ctx.session_id, ctx.committed_seq, visible)
    bound = bound_lookup(policy, Map.drop(ctx, [:original_entry?]), lookup)
    reader = checked_reader(bound, query, agent)

    SourceMemory.prepare(request, ctx,
      namespace: @namespace,
      trigger: :input_ref,
      reason: reason(policy, restricted?),
      required: policy.required,
      max_bytes: policy.max_bytes,
      timeout_ms: policy.timeout_ms,
      bind: fn context -> if restricted?, do: :skip, else: bind(context, policy, offered) end,
      select: fn _, context ->
        select(episodes, query, context, Map.put(policy, :visible, visible))
      end,
      authorize: fn context -> grant(context, policy) end,
      lookup: reader
    )
  end

  defp reason(_, true), do: "workflow_restricted"
  defp reason(%{keys: []}, false), do: "active_task"
  defp reason(_, false), do: "explicit_keys"

  # Check the pinned, authorized span, after resolving competition. A
  # veto must never promote the runner-up or affect deliberate lookup.
  defp checked_reader(read, {:ok, text}, %{tool: %{controls: %{quote_supported?: check}}}) do
    fn scope, keys, revision, selected ->
      with {:ok, rows} = result <- read.(scope, keys, revision, selected),
           true <- Enum.all?(rows, &check.(&1, text)) or {:abstain, :unsupported, :skipped, nil},
           do: result
    end
  end

  defp checked_reader(read, _, _), do: read

  # An earlier hook can narrow one tool family without revoking a
  # separate, required session batch. Check only the selected path.
  defp episode_path(_, %{episodes: nil}), do: :disabled

  defp episode_path(request, policy) do
    cond do
      Enum.any?(EpisodeReader.tools(policy), &(&1 not in request.tools)) -> :removed
      episode_follow_up?(request.entries) -> :follow_up
      true -> :available
    end
  end

  # An explicit episode read already occupies this wave. Do not rank
  # again using the prompt behind it, or any text that the tool returned.
  defp episode_follow_up?(entries) do
    entries
    |> SourceMemory.recent()
    |> Enum.take_while(&(&1.type != :user))
    |> Enum.any?(
      &(&1.type == :tool_result and &1.payload["name"] in ["episode_search", "episode_fetch"])
    )
  end

  # A tool wave can still carry the first user message. It cannot
  # authorize another passive disclosure of that message.
  defp follow_up?(entries, %{keys: [], agent_memory: %{tool: %{controls: %{automatic_search: _}}}}) do
    entries
    |> SourceMemory.recent()
    |> Enum.take_while(&(&1.type != :user))
    |> Enum.any?(&(&1.type == :tool_result))
  end

  defp follow_up?(_, _), do: false

  defp query(entries, %{prompt_entry: %{id: id}} = ctx, policy) do
    case Enum.find(SourceMemory.recent(entries), &(&1.type == :user)) do
      %{id: ^id, payload: %{"source" => "notification", "notification_id" => event}} = trigger ->
        if registered?(ctx, policy) and ctx.original_entry?.(trigger),
          do: {:notification, event},
          else: :skip

      %{id: ^id} = trigger ->
        if Retrieval.ordinary_turn?(ctx), do: input(trigger, ctx, policy.keys), else: :skip

      _ ->
        :skip
    end
  end

  defp query(_, _, _), do: :skip

  defp input(%{meta: %{"continuity_withheld" => true}}, _, _), do: :skip

  defp input(trigger, ctx, [_ | _]),
    do: if(ctx.original_entry?.(trigger), do: :explicit, else: :skip)

  defp input(trigger, ctx, []) do
    case Retrieval.query(trigger, ctx) do
      {:ok, text} -> {:ok, :binary.copy(text)}
      :skip -> :skip
    end
  end

  defp bind(_ctx, _policy, false), do: :deny

  defp bind(ctx, policy, true) do
    if is_nil(policy.capture) or project?(policy) or
         Capture.ready?(policy.capture, %{ctx.session_id => ctx.committed_seq}),
       do: policy.authorize.(ctx.session_id),
       else: {:error, :capture_pending}
  end

  defp select(_, :skip, _, _), do: :skip

  defp select(:removed, :explicit, _, %{episodes: %{pins: [_ | _]}}), do: :deny

  defp select(_, :explicit, ctx, %{episodes: %{pins: [_ | _]}} = policy),
    do: EpisodeReader.select(:explicit, ctx, policy, @namespace)

  defp select(_, :explicit, _, %{revisions: nil, keys: keys}), do: {:ok, keys}
  defp select(_, :explicit, _, policy), do: {:ok, policy.keys, policy.revisions}

  defp select(episodes, input, ctx, policy) do
    # Bind the reader before exposing the query to a task selector. On
    # retry the task must still apply and the previously dispatched pins
    # must still resolve. A newly relevant key cannot replace one mid-retry.
    {:ok, scope, epoch, revision} = ctx.recall_grant

    bound = %{
      session_id: ctx.session_id,
      scope: scope,
      epoch: epoch,
      workspace_revision: revision
    }

    focused(focus(input, bound, policy, ctx), episodes, input, ctx, policy)
  end

  defp focused({:automatic, select}, :available, {:ok, text}, ctx, policy) do
    with {:ok, keys, pins, _} = result <- ProjectFocus.select(select, text, ctx, policy),
         :ok <- check_project(ctx, keys, pins),
         do: result
  end

  defp focused({:automatic, _}, _, _, _, _), do: :deny
  defp focused({:episodes, _}, :removed, _, _, _), do: :deny

  defp focused({:episodes, filters}, :available, _, ctx, policy) when is_map(filters),
    do: EpisodeReader.select(filters, ctx, policy, @namespace)

  defp focused({:episodes, _}, _, _, _, _), do: :skip

  defp focused(
         {:ok, keys, pins, %{project: _}} = result,
         episodes,
         input,
         ctx,
         %{focus: :local} = policy
       ) do
    with :ok <- check_project(ctx, keys, pins),
         :ok <- unambiguous(episodes, input, keys, ctx, policy),
         do: result
  end

  defp focused({:ok, _, _, _}, _, _, _, _), do: :skip

  defp focused(selected, _, _, ctx, _),
    do: if(ctx.retry, do: retry_selection(selected, ctx), else: selected)

  defp check_project(ctx, keys, pins) do
    if ctx.retry && Retrieval.previous(ctx, @namespace) != {:ok, keys, pins},
      do: {:error, :stale},
      else: :ok
  end

  # Only a literal key disambiguates two authorized project sources.
  # A topic may have plausible matches in both keys and captured history.
  # A retry still has to prove that the previous key is uncontested.
  defp unambiguous(:follow_up, _, _, _, _), do: :skip
  defp unambiguous(:removed, _, _, _, _), do: :deny
  defp unambiguous(:disabled, _, _, _, _), do: :ok

  defp unambiguous(:available, {:ok, query}, [key], ctx, policy) do
    if EpisodeReader.automatic?(policy.episodes) and String.downcase(String.trim(query)) != key,
      do: EpisodeReader.uncontested(query, ctx, policy),
      else: :ok
  end

  defp focus({:notification, event}, bound, policy, _) do
    case policy.episodes.trigger.(event, bound) do
      {:episodes, _} = response -> response
      _ -> :skip
    end
  end

  defp focus({:ok, text}, _, %{focus: :local} = policy, ctx),
    do: LocalFocus.select(text, ctx, policy.agent_memory, policy.visible)

  defp focus({:ok, text}, _, %{focus: nil}, _), do: {:episodes, %{text: text}}
  defp focus({:ok, text}, bound, policy, _), do: policy.focus.(text, bound)

  defp bound_lookup(policy, ctx, lookup) do
    fn
      scope, keys, revision, nil ->
        if policy.focus != :local or policy.keys != [] or
             AgentMemory.permitted?(policy.agent_memory.tool, :session, keys, ctx),
           do: lookup.(scope, keys, revision),
           else: {:error, :unauthorized}

      scope, keys, _, %{project: grant} = selected ->
        confirm(scoped(grant, scope, keys), selected)

      scope, _, _, selected ->
        confirm(EpisodeReader.lookup(policy, ctx, scope, selected), selected)
    end
  end

  defp confirm({:ok, _} = result, %{verify: verify}) do
    with :ok <- verify.(), do: result
  end

  defp confirm(result, _), do: result

  defp retry_selection(selected, ctx) do
    with {:ok, keys, _} = previous <- Retrieval.previous(ctx, @namespace),
         true <- selected in [{:ok, keys}, previous] do
      previous
    else
      _ -> {:error, :stale}
    end
  end

  # Local selection checks the matching tool's list and recall grants.
  # Check the selected lifetime again at lookup.
  defp grant(ctx, %{focus: :local, keys: []} = policy), do: policy.authorize.(ctx.session_id)

  defp grant(ctx, policy) do
    agent = policy.agent_memory
    lifetime = if project?(policy), do: :project, else: :session

    if is_nil(agent) or AgentMemory.permitted?(agent.tool, lifetime, ctx.memory_keys, ctx),
      do: policy.authorize.(ctx.session_id),
      else: :deny
  end

  defp project?(%{agent_memory: %{keys: [_ | _]}}), do: true
  defp project?(_), do: false

  defp lookup(policy, session, id, seq, visible) do
    automatic? = policy.keys == []

    if project?(policy) do
      memory = Tool.durable(policy.agent_memory.tool)
      fn scope, keys, _ -> scoped(memory, scope, keys) end
    else
      read = reader(policy.capture, session, id, seq)

      fn scope, keys, revision ->
        eligible(read.(scope, keys, revision), session, visible, automatic?)
      end
    end
  end

  defp reader(nil, session, id, _) do
    memory = Memory.local({:session, session}, id, :read_only)
    fn scope, keys, _ -> scoped(memory, scope, keys) end
  end

  defp reader(capture, _session, id, seq), do: &Capture.lookup(capture, %{id => seq}, &1, &2, &3)

  defp scoped(memory, scope, keys) do
    with {:ok, rows} <- Memory.recall(memory, keys),
         do: {:ok, Enum.map(rows, &Map.put(&1, "scope", scope))}
  end

  # Only a real cut authorizes filling an absence. If a hook has removed a
  # message, or /clear or a fork ended this history, the ID is absent from
  # both sets. SourceMemory separately validates still-visible excerpts.
  defp eligible({:error, _} = error, _, _, _), do: error

  defp eligible({:ok, rows}, session, visible, automatic?) do
    missing =
      for row <- rows,
          not MapSet.member?(visible, row["entry_id"]),
          uniq: true,
          do: row["entry_id"]

    cond do
      automatic? and Enum.any?(rows, &(&1["kind"] != "decision")) -> {:error, :not_found}
      missing == [] -> {:ok, rows}
      missing -- Session.summarized_entry_ids(session, missing) == [] -> {:ok, rows}
      true -> {:error, :unauthorized}
    end
  end
end
