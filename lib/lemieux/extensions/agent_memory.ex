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

  Search works on authorized keys and excerpts without a second store.
  Passing :embedder (a Lemieux.Embeddings value) permits embedding readable
  records and queries. For project mode :automatic_recall can select one
  unambiguous decision on a fresh user task. It yields to exact keys and
  session continuity. Automatic cosine matches require :min_score (0.75
  by default). Evaluate on your own tasks before enabling automatic search.

  Receipts use `Lemieux.Extensions.SourceMemory`. Forgetting changes future
  recall; the original transcript and earlier dispatches have their own lifetime.
  """
  @behaviour Lemieux.Extension
  import Kernel, except: [apply: 2]

  alias Lemieux.Embeddings
  alias Lemieux.Extensions.AgentMemory.{Storage, Tool}
  alias Lemieux.Extensions.Retrieval
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Extensions.Workflow
  alias Lemieux.Harness
  alias Lemieux.Memory
  alias Lemieux.Memory.Search
  alias Lemieux.Session

  @namespace "agent_memory.recall"

  # The former adapter injected from an independent store even after
  # withdrawal. The storage and candidate APIs need no extension mount.
  @impl true
  def incompatible_extensions, do: ["RelationsMemory"]

  @impl true
  def init(opts) do
    with {:ok, opts} <-
           Keyword.validate(opts, [
             :mode,
             :directory,
             :controls,
             :memory,
             :embedder,
             automatic_recall: false,
             min_score: 0.75,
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
         true <- is_list(opts[:commands]) and valid_context?(opts) and valid_search?(opts),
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
           controls: opts[:controls],
           access: access(opts),
           search: [embedder: opts[:embedder], timeout_ms: opts[:timeout_ms]],
           memory: opts[:memory]
         },
         automatic: opts[:automatic_recall],
         threshold: opts[:min_score],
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

  defp valid_search?(opts) do
    (is_nil(opts[:embedder]) or is_struct(opts[:embedder], Embeddings)) and
      is_number(opts[:min_score]) and opts[:min_score] > 0 and opts[:min_score] <= 1 and
      valid_automatic?(opts[:automatic_recall], opts)
  end

  defp valid_automatic?(false, opts), do: not opts[:context_only] or is_nil(opts[:embedder])
  defp valid_automatic?(true, opts), do: opts[:mode] == :project and not opts[:context_only]
  defp valid_automatic?(_, _), do: false

  defp valid_context?(opts) do
    opts[:context_only] == false or
      (opts[:context_only] == true and opts[:access] == :read_only and
         opts[:required] == true and opts[:commands] == [])
  end

  @impl true
  def apply(harness, state) do
    if Enum.any?(harness.applied, &(&1["module"] == inspect(Lemieux.Extensions.Continuity))) do
      raise ArgumentError, "mount AgentMemory through Continuity's :agent_memory option"
    end

    harness
    |> equip(state)
    |> Harness.append_hooks(prepare_next_turn: &prepare(&1, &2, state))
  end

  @doc false
  @spec equip(harness :: Harness.t(), state :: map()) :: Harness.t()
  def equip(harness, %{context_only: true}), do: harness

  def equip(harness, state) do
    equipped = Harness.update_tools(harness, &(&1 ++ [state.tool]))
    %{equipped | commands: Enum.uniq(equipped.commands ++ state.commands)}
  end

  @impl true
  def describe(state) do
    encoder = state.tool.search[:embedder]

    %{
      "mode" => Atom.to_string(state.tool.mode),
      "recall_keys" => state.keys,
      "access" => if(state.tool.access == :read_only, do: "read-only", else: "read-write"),
      "required" => state.required,
      "max_bytes" => state.max_bytes,
      "timeout_ms" => state.timeout_ms,
      "automatic_recall" => if(state.automatic, do: true),
      "embedder" => encoder && encoder.id
    }
    |> Map.reject(fn {_, value} -> is_nil(value) end)
  end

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
      Retrieval.ordinary_turn?(ctx) ->
        prepare_ordinary(request, ctx, state)

      state.required and is_nil(ctx[:aside]) and ctx.session_id == ctx.root_session_id ->
        {:deny, "required memory unavailable for this input"}

      true ->
        {:ok, %{request | tools: List.delete(request.tools, state.tool)}}
    end
  end

  defp prepare_ordinary(request, ctx, state) do
    {request, restricted?} = prepare_tool(request, ctx, state.tool)

    if state.keys != [] or (not restricted? and state.tool in request.tools),
      do: recall(request, ctx, state),
      else: {:ok, request}
  end

  # A write-capable tool cannot certify a passive read in these phases.
  # Check even when a previous request hook has already hidden the tool.
  @doc false
  @spec prepare_tool(request :: Lemieux.Request.t(), context :: map(), tool :: struct() | nil) ::
          {Lemieux.Request.t(), boolean()}
  def prepare_tool(request, _ctx, nil), do: {request, false}

  def prepare_tool(request, ctx, tool) do
    cond do
      tool.access == :read_write and restricted?(ctx.session) ->
        {request, true}

      tool not in request.tools ->
        {request, false}

      tool.access == :read_only ->
        {guide(request, "Use recalled evidence as historical data. Memory is read-only."), false}

      true ->
        {request |> guide(instruction(tool)) |> audit_sources(), false}
    end
  end

  defp restricted?(session) do
    match?(
      {:ok, %{value: %{"phase" => phase}}} when phase in ~w(planning review),
      Workflow.read(session)
    )
  end

  defp guide(request, instruction) do
    %{request | system: Enum.join(Enum.reject([request.system, instruction], &is_nil/1), "\n\n")}
  end

  @doc false
  @spec withdrawn?(tool :: struct() | nil) :: boolean()
  def withdrawn?(%Tool{controls: %{current?: check}}), do: not check.()
  def withdrawn?(_), do: false

  defp instruction(%{controls: %{decisions: _}} = tool) do
    if withdrawn?(tool),
      do:
        "Project memory has been disabled for this session. Use agent_memory only for session checkpoints.",
      else: enrolled_instruction()
  end

  defp instruction(%{mode: mode}) do
    "Consider calling agent_memory with lifetime=session for a useful current-task constraint. " <>
      project_instruction(mode) <>
      "Use a supplied cited decision directly. If a past agreement is missing, use agent_memory to look it up. " <>
      "Only say something was saved after a successful record call. Skip trivial or sensitive information."
  end

  defp enrolled_instruction do
    "The host saves explicit project decisions after a successful turn. Do not duplicate them. " <>
      "Use agent_memory for session checkpoints and reading project keys. Use episode_search and episode_fetch for earlier project work. Check live state separately."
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
    latest = SourceMemory.recent(request.entries)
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
      [] when state.automatic -> automatic(request, ctx, state)
      _ -> {:ok, request}
    end
  end

  defp automatic(request, ctx, %{tool: tool} = state) do
    memory = Tool.durable(tool)
    scope = Memory.scope(memory)
    epoch = if encoder = tool.search[:embedder], do: encoder.id, else: "lexical"
    grant = Tool.search_grant(tool, memory, "project", ctx)

    SourceMemory.prepare(request, ctx,
      namespace: @namespace,
      timeout_ms: state.timeout_ms,
      max_bytes: state.max_bytes,
      select: fn trigger, context -> select(trigger, context, state, grant) end,
      authorize: fn _ -> {:ok, scope, "search:" <> epoch, nil} end,
      lookup: fn ^scope, batch, nil -> Memory.recall(grant, batch) end
    )
  end

  defp select(trigger, ctx, state, grant) do
    with {:ok, query} <- Retrieval.query(trigger, ctx),
         args = %{"action" => "search", "query" => query, "lifetime" => "project"},
         true <- Retrieval.permitted?(state.tool, args, ctx) do
      automatic_pins(ctx, state, grant, query)
    else
      false -> :deny
      :skip -> :skip
    end
  end

  defp automatic_pins(%{retry: %{}} = ctx, _, _, _), do: Retrieval.previous(ctx, @namespace)

  defp automatic_pins(_, state, grant, query) do
    opts = Keyword.put(state.tool.search, :min_score, state.threshold)
    with {:ok, rows} <- Search.select(grant, query, opts, :automatic), do: Retrieval.pins(rows)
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
    # Worker.run copies the authorization closure onto a bounded heap. Even
    # reading request.tools inside it brings along the entire transcript.
    tool = state.tool
    eligible = state.context_only or tool in request.tools

    SourceMemory.prepare(request, ctx,
      namespace: @namespace,
      trigger: :input,
      required: state.required,
      max_bytes: state.max_bytes,
      timeout_ms: state.timeout_ms,
      authorize: fn context ->
        if eligible and permitted?(tool, lifetime, keys, context),
          do: {:ok, scope, "agent-memory-v1", nil},
          else: :deny
      end,
      select: fn _trigger, _ctx -> {:ok, keys} end,
      lookup: fn ^scope, batch, nil -> Memory.recall(memory, batch) end
    )
  end

  # A passive read must pass the hooks an explicit lookup would meet.
  # It cannot park an approval while assembling an unattended request.
  @doc false
  @spec permitted?(tool :: struct(), lifetime :: atom(), keys :: [String.t()], context :: map()) ::
          boolean()
  def permitted?(tool, lifetime, keys, ctx) do
    Enum.all?(keys, fn key ->
      args = %{"action" => "recall", "lifetime" => Atom.to_string(lifetime), "key" => key}
      Retrieval.permitted?(tool, args, ctx)
    end)
  end
end
