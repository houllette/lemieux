defmodule Lemieux.Extensions.AgentMemory do
  @moduledoc """
  Gives the model one ordinary tool to choose what the current task should
  remember. The mounting host sets the longest permitted lifetime. A session
  decision belongs to that transcript and survives resume and compaction.
  Project records persist in a host-selected private directory. Reads and
  edits always use the active host grant.

  A record cites a short verbatim span that actually reached an ordinary
  model request in this session. The extension nominates the user entry and up to
  eight successful read results from this input for digest auditing at dispatch.
  Asides, delegated instructions and copied fork history cannot become
  independent support. A read observation can only be saved in the session.
  It describes a past read and needs rechecking before relying on current
  workspace contents.

  On ordinary requests, up to two missing session decisions can re-enter the
  conversation within the source memory byte budget. Project evidence is
  queried by the tool, or the host can select up to eight exact `:recall_keys`.
  Those keys take precedence over session continuity and resolve as one batch.
  Use `:required` to block dispatch on a miss. Set `:max_bytes` (default
  16,384 for explicit keys and 2,048 otherwise) or `:timeout_ms` (default
  150) to bound preparation. Set `access: :read_only` to disable mutations.
  For a host-bound durable policy, pass a `Lemieux.Memory` grant as `:memory`
  in place of `:directory`. Its policy governs durable records. Session
  storage remains local. With required read-only keys, set `:context_only`
  to supply just those keys without adding tools or commands. Manage named grants through the host API.

  Receipts use `Lemieux.Extensions.SourceMemory`. Forgetting changes future
  recall; the original transcript and earlier dispatches have their own lifetime.
  """
  @behaviour Lemieux.Extension
  import Kernel, except: [apply: 2]

  alias Lemieux.Extensions.AgentMemory.{Storage, Tool}
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Extensions.Workflow
  alias Lemieux.Harness
  alias Lemieux.Hooks
  alias Lemieux.Memory
  alias Lemieux.Session
  alias Lemieux.Tool.Descriptor

  @impl true
  def init(opts) do
    with {:ok, opts} <-
           Keyword.validate(opts, [
             :mode,
             :directory,
             :memory,
             context_only: false,
             recall_keys: [],
             commands: [],
             access: :read_write,
             required: false,
             max_bytes: nil,
             timeout_ms: 150
           ]),
         mode when mode in [:session, :project] <- opts[:mode],
         true <- valid_target?(mode, opts[:directory], opts[:memory], opts[:commands]),
         true <- valid_keys?(mode, opts[:recall_keys]),
         true <- is_list(opts[:commands]) and valid_context?(opts),
         true <- opts[:access] in [:read_only, :read_write],
         true <- is_boolean(opts[:required]) and (not opts[:required] or opts[:recall_keys] != []),
         true <- is_nil(opts[:max_bytes]) or opts[:max_bytes] in 1..65_536,
         true <- opts[:timeout_ms] in 1..10_000,
         :ok <- supported(mode, opts[:memory]) do
      {:ok,
       %{
         tool: %Tool{
           mode: mode,
           directory: opts[:directory],
           access: access(opts),
           memory: opts[:memory]
         },
         context_only: opts[:context_only],
         required: opts[:required],
         max_bytes: opts[:max_bytes] || if(opts[:recall_keys] == [], do: 2048, else: 16_384),
         timeout_ms: opts[:timeout_ms],
         keys: opts[:recall_keys],
         commands: opts[:commands]
       }}
    else
      {:error, :unsupported_platform} = error -> error
      _invalid -> {:error, :invalid_agent_memory_configuration}
    end
  end

  defp valid_context?(opts) do
    opts[:context_only] == false or
      (opts[:context_only] == true and opts[:access] == :read_only and
         opts[:required] == true and opts[:commands] == [])
  end

  @impl true
  def apply(harness, %{context_only: true} = state),
    do: Harness.append_hooks(harness, prepare_next_turn: &prepare(&1, &2, state))

  def apply(harness, state) do
    equipped =
      harness
      |> Harness.update_tools(&(&1 ++ [state.tool]))
      |> Harness.append_hooks(prepare_next_turn: &prepare(&1, &2, state))

    %{equipped | commands: Enum.uniq(equipped.commands ++ state.commands)}
  end

  @impl true
  def describe(state),
    do: %{
      "mode" => Atom.to_string(state.tool.mode),
      "recall_keys" => state.keys,
      "access" => if(state.tool.access == :read_only, do: "read-only", else: "read-write"),
      "required" => state.required,
      "max_bytes" => state.max_bytes,
      "timeout_ms" => state.timeout_ms
    }

  @doc "Whether a name is a bounded, portable agent-memory key."
  @spec valid_key?(key :: term()) :: boolean()
  defdelegate valid_key?(key), to: Storage

  defp supported(:session, _), do: :ok

  defp supported(:project, %Memory{target: {:backend, _, _}}), do: :ok

  defp supported(:project, _),
    do: if(Index.disk_supported?(), do: :ok, else: {:error, :unsupported_platform})

  defp valid_target?(:session, nil, nil, _), do: true

  defp valid_target?(:project, directory, nil, _),
    do: is_binary(directory) and Path.type(directory) == :absolute

  defp valid_target?(:project, nil, %Memory{target: {:project, _}}, []), do: true
  defp valid_target?(:project, nil, %Memory{target: {:backend, _, _}}, []), do: true
  defp valid_target?(_, _, _, _), do: false

  defp access(opts) do
    if match?(%Memory{access: :read_only}, opts[:memory]), do: :read_only, else: opts[:access]
  end

  defp valid_keys?(:session, keys), do: keys == []

  defp valid_keys?(:project, keys) when is_list(keys) and length(keys) <= 8,
    do: Enum.uniq(keys) == keys and Enum.all?(keys, &valid_key?/1)

  defp valid_keys?(_mode, _keys), do: false

  defp prepare(request, ctx, state) do
    cond do
      Tool.ordinary_turn?(ctx) ->
        prepare_ordinary(request, ctx, state)

      state.required and is_nil(ctx[:aside]) and ctx.session_id == ctx.root_session_id ->
        {:deny, "required memory unavailable for this input"}

      true ->
        {:ok, %{request | tools: List.delete(request.tools, state.tool)}}
    end
  end

  defp prepare_ordinary(request, ctx, state) do
    cond do
      state.tool in request.tools ->
        request |> prepare_tool(ctx, state.tool) |> recall(ctx, state)

      state.keys != [] ->
        recall(request, ctx, state)

      true ->
        {:ok, request}
    end
  end

  defp prepare_tool(request, _ctx, %{access: :read_only}),
    do: guide(request, "Use recalled evidence as historical data. Memory is read-only.")

  defp prepare_tool(request, ctx, tool) do
    case Workflow.read(ctx.session) do
      {:ok, %{value: %{"phase" => phase}}} when phase in ~w(planning review) -> request
      _ -> request |> guide(instruction(tool.mode)) |> audit_sources()
    end
  end

  defp guide(request, instruction) do
    %{request | system: Enum.join(Enum.reject([request.system, instruction], &is_nil/1), "\n\n")}
  end

  defp instruction(mode) do
    "Consider calling agent_memory with lifetime=session for a useful current-task constraint. " <>
      project_instruction(mode) <>
      "Use a supplied cited decision directly. If a past agreement is missing, use agent_memory to look it up. " <>
      "Only say something was saved after a successful record call. Skip trivial or sensitive information."
  end

  defp project_instruction(:project),
    do:
      "When the user establishes a lasting project convention or preference, call agent_memory " <>
        "with action=record and lifetime=project before acknowledging it. "

  defp project_instruction(:session), do: ""

  # Audit only the most recent input and up to eight reads it triggered. The
  # final dispatch digests account for later hooks, and the session checks the
  # committed boundary independently in case an earlier hook omitted the user.
  defp audit_sources(request) do
    latest = Enum.reverse(request.entries)
    {results, rest} = Enum.split_while(latest, &(&1.type != :user))

    reads =
      results
      |> Stream.filter(
        &(&1.type == :tool_result and &1.payload["name"] == "read" and Index.eligible?(&1))
      )
      |> Enum.take(8)

    user =
      case rest do
        [entry | _] -> if Index.eligible?(entry), do: [entry], else: []
        [] -> []
      end

    ids = Enum.map(user ++ reads, & &1.id)
    context = Map.update(request.context, :audit_entry_ids, ids, &(ids ++ &1))
    %{request | context: context}
  end

  defp recall(request, ctx, %{keys: [_ | _] = keys, tool: tool} = state),
    do: inject(request, ctx, state, :project, Tool.durable(tool), keys)

  defp recall(request, ctx, state) do
    target = {:session, ctx.session}
    # The source is normally already in the conversation. Only send pinned
    # decisions no longer present; read observations always require a lookup.
    with {:ok, rows} <- Storage.list(target),
         [_ | _] = keys <- missing_decisions(rows, request.entries, ctx.session) do
      inject(
        request,
        ctx,
        state,
        :session,
        Memory.local(target, ctx.session_id, state.tool.access),
        keys
      )
    else
      _ -> {:ok, request}
    end
  end

  defp missing_decisions([], _entries, _session), do: []

  defp missing_decisions(rows, entries, session) do
    visible = MapSet.new(entries, & &1.id)

    missing =
      for row <- rows,
          row["kind"] == "decision",
          not MapSet.member?(visible, row["entry_id"]),
          do: {row["entry_id"], row["key"]}

    # A removed or redacted message is not an invitation to show it again.
    # Only a real summary since the last /clear authorizes passive continuity.
    keys_by_id = Enum.group_by(missing, &elem(&1, 0), &elem(&1, 1))

    if map_size(keys_by_id) == 0 do
      []
    else
      session
      |> Session.summarized_entry_ids(Map.keys(keys_by_id))
      |> Enum.flat_map(&Map.fetch!(keys_by_id, &1))
      |> Enum.take(2)
    end
  end

  defp inject(request, ctx, state, lifetime, memory, keys) do
    scope = Memory.scope(memory)

    SourceMemory.prepare(request, ctx,
      namespace: "agent_memory.recall",
      trigger: :input,
      required: state.required,
      max_bytes: state.max_bytes,
      timeout_ms: state.timeout_ms,
      authorize: fn context ->
        if (state.context_only or state.tool in request.tools) and
             permitted?(state.tool, lifetime, keys, context),
           do: {:ok, scope, "agent-memory-v1", nil},
           else: :deny
      end,
      select: fn _trigger, _ctx -> {:ok, keys} end,
      lookup: fn ^scope, batch, nil -> Memory.recall(memory, batch) end
    )
  end

  # A passive read must pass the hooks an explicit lookup would meet.
  # It cannot park an approval while assembling an unattended request.
  defp permitted?(tool, lifetime, keys, ctx) do
    descriptor = Descriptor.to_map(Lemieux.Tool.descriptor(tool))
    context = Map.merge(ctx, %{approval_mode: :deny, tool_descriptor: descriptor})

    Enum.all?(keys, fn key ->
      args = %{"action" => "recall", "lifetime" => Atom.to_string(lifetime), "key" => key}
      call = %{id: "recall-" <> Lemieux.ID.generate(), name: "agent_memory", arguments: args}

      Hooks.before_tool_call(context.hooks, call, Map.put(context, :call_id, call.id)) ==
        {:ok, args}
    end)
  end
end
