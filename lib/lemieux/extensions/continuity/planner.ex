defmodule Lemieux.Extensions.Continuity.Planner do
  @moduledoc false

  alias Lemieux.Extensions.{AgentMemory, Retrieval, SourceMemory}
  alias Lemieux.Extensions.AgentMemory.Tool
  alias Lemieux.Extensions.Continuity.Redaction
  alias Lemieux.Extensions.SourceMemory.Capture
  alias Lemieux.Memory
  alias Lemieux.Request
  alias Lemieux.Session

  @namespace "continuity.recall"

  @spec prepare(request :: Request.t(), context :: map(), policy :: map()) ::
          {:ok, Request.t()} | {:deny, String.t()}
  def prepare(request, ctx, policy) do
    request = Redaction.audit(request)
    agent = policy.agent_memory

    cond do
      Retrieval.ordinary_turn?(ctx) ->
        request =
          if agent && agent.tool in request.tools,
            do: AgentMemory.prepare_tool(request, ctx, agent.tool),
            else: request

        recall(request, ctx, policy)

      policy.required and is_nil(ctx.aside) and ctx.session_id == ctx.root_session_id ->
        {:deny, "required memory unavailable for this input"}

      agent != nil ->
        {:ok, %{request | tools: List.delete(request.tools, agent.tool)}}

      true ->
        {:ok, request}
    end
  end

  defp recall(request, _ctx, %{keys: [], focus: nil}), do: {:ok, request}

  defp recall(request, ctx, policy) do
    # Extract authored text in the preparation task, before crossing the
    # bounded worker's heap. Neither the request nor original_entry? may
    # become part of a selector/authorizer closure.
    query = query(request.entries, ctx, policy)

    visible =
      for e <- request.entries, e.type in [:user, :tool_result], into: MapSet.new(), do: e.id

    agent = policy.agent_memory
    offered = is_nil(agent) or agent.context_only or agent.tool in request.tools
    lookup = lookup(policy, ctx.session, ctx.session_id, ctx.committed_seq, visible)
    reason = if policy.keys == [], do: "active_task", else: "explicit_keys"

    SourceMemory.prepare(request, ctx,
      namespace: @namespace,
      trigger: :input_ref,
      reason: reason,
      required: policy.required,
      max_bytes: policy.max_bytes,
      timeout_ms: policy.timeout_ms,
      bind: fn context -> bind(context, policy, offered) end,
      select: fn trigger, context -> select(trigger, query, context, policy) end,
      authorize: fn context -> grant(context, policy) end,
      lookup: lookup
    )
  end

  defp query(entries, %{prompt_entry: %{id: id}} = ctx, policy) do
    case Enum.find(Enum.reverse(entries), &(&1.type == :user)) do
      %{id: ^id} = trigger -> input(trigger, ctx, policy.keys)
      _ -> :skip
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
  defp select(_, :explicit, _, %{revisions: nil, keys: keys}), do: {:ok, keys}
  defp select(_, :explicit, _, policy), do: {:ok, policy.keys, policy.revisions}

  defp select(_, {:ok, text}, ctx, policy) do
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

    selected = policy.focus.(text, bound)
    if ctx.retry, do: retry_selection(selected, ctx), else: selected
  end

  defp retry_selection(selected, ctx) do
    with {:ok, keys, _} = previous <- Retrieval.previous(ctx, @namespace),
         true <- selected in [{:ok, keys}, previous] do
      previous
    else
      _ -> {:error, :stale}
    end
  end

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
