defmodule Lemieux.Extensions.Continuity do
  @moduledoc """
  Session continuity for interactive lmx and embedding hosts. Mount this extension after
  configuring the harness's compaction strategy. Managed cuts carry bounded
  provenance. Both ordinary requests and the next summarizer recheck earlier
  dependencies, including the original references behind inherited summaries.
  A missing grant, incomplete capture or an unverified legacy summary cannot
  establish a valid dependency.

  Supply a local `:authorize` callback receiving the session ID. Return
  `{:ok, scope, epoch, workspace_revision_or_nil}` only for a current authenticated
  grant over this session or return `:deny`. Never call the session from the
  callback. It is also used during synchronous compaction projections. Pass
  the host-supervised `Lemieux.Extensions.SourceMemory.Capture` as `:capture`
  when projecting passively approved evidence. Session memory checkpoints
  are read directly from the transcript.

  With a nested memory tool, set `focus: :local` for conservative selection
  among this session's saved decisions. It restores one matching checkpoint
  after a cut or the only active decision on an explicit continuation.
  An ambiguous or unrelated question gets no checkpoint. If there is no
  matching checkpoint, a configured episode reader can check earlier work.
  The default selector runs locally. An enrolled lmx session configured
  with `memory_search` in `auto` mode also checks eligible prompts for
  local semantic suggestions. It defers selection until request rewrites
  finish so a redaction or tool restriction can prevent disclosure. Only
  a supported decision can add a quotation.

  For host-specific passive recall add `:focus`, a function of the original authored query
  and a map with `:session_id`, `:scope`, `:epoch` and `:workspace_revision`.
  Return `{:ok, keys}`, `{:ok, keys, revisions}` or `:skip`. Consult the
  authenticated task and skip unrelated, ambiguous or conflicting inputs.
  Only a real cut since the last clear or fork can restore a missing source.
  Supplying `:recall_keys` instead selects an exclusive batch of one to
  eight keys. Optionally supply ordered `:recall_revisions`. With
  `required: true` the complete batch must survive all later hooks and
  resolve unchanged during retries and tool waves.

  For earlier sessions, pass `episodes: [reader: &Host.history/1]`.
  The reader takes the current session ID and returns
  `{:ok, grant}` with a current `Lemieux.Memory.Episodes` grant,
  `:deny` or `{:error, :capture_pending}`. It runs during projection too.
  Check all participating writers against independent committed positions.
  Keep the callback local and never call the session from it.

  With that option, `:focus` may return `{:episodes, filters}` for
  `Lemieux.Memory.Episodes.search/3`. Use `kind: :decision` for a standing
  constraint and supply the task and time window for historical events.
  A skip or an unsuccessful batch ends selection. Without focus, the
  authored words are the only search terms. Within `:episodes`, set
  `:mode` to `:automatic` (default), `:tool` or `:both`. The latter two
  expose `episode_search` and `episode_fetch`. For a registered host event,
  `:trigger` receives only its notification ID and the bound focus context.
  Return `{:episodes, filters}` or `:skip`. For an exclusive pinned batch,
  supply `:pins` from an earlier search instead of other explicit keys.

  Within `:episodes`, pass a host-approved `:embedder` and authorize
  `:embed` on the reader grant to enrich explicit word searches. This
  discloses the explicit query and authorized excerpts to the encoder.
  Declining that permission keeps word search available. This option
  never sends automatic queries to the embedder. The configured lmx
  search above has its own grant and deadline.

  If the host maintains a fully authorized relationship index, supply
  `:relationships` in `:episodes`. Its two-argument callback accepts a
  narrowed history grant and a structured relationship query and must
  return only key/revision pairs. See `Lemieux.Memory.Episodes.search/3`.
  Explicit searches expose the extra fields only when configured.
  Automatic traversal needs a structured query from a trusted selector.
  The route and pins are checked again under the same delivery budget.

  Omit all selectors to manage summaries alone. When selecting evidence,
  source-dependent summaries remain available to the authorized summarizer
  but cannot bypass selection in an ordinary prompt. To offer the existing
  memory tool, include `agent_memory: [mode: :session]` here. This shares
  one planner with the passive path. A nested explicit project batch takes
  priority over focus. Automatic project search is available with local focus.
  With a grant opened by `Lemieux.Memory.Promotion`, explicit project keys
  also bind the answer and any later summary to the durable scope.

  The shared `:timeout_ms` defaults to 150. Added encoded input is limited
  by `:max_bytes` (2,048 by default or 16,384 for explicit keys),
  `:max_tokens` (one token per byte conservatively) and optionally a pair
  of `:max_cost_usd` and `:input_usd_per_million`. The smallest applicable
  allowance wins. Read final delivery using `Lemieux.Memory.receipt/3` with
  the namespace `"continuity.recall"`.

  Removing a source affects future projections. Historical transcripts,
  previous requests and backups remain subject to host retention.
  """
  @behaviour Lemieux.Extension

  alias Lemieux.Compaction
  alias Lemieux.Contract
  alias Lemieux.Extensions.AgentMemory
  alias Lemieux.Extensions.Continuity.{EpisodeReader, Planner, Strategy}
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Harness
  alias Lemieux.Harness.Validation
  alias Lemieux.RepositoryContext.Worker

  @options [
    :authorize,
    :max_bytes,
    :max_tokens,
    :max_cost_usd,
    :input_usd_per_million,
    focus: nil,
    episodes: nil,
    agent_memory: nil,
    capture: nil,
    recall_keys: [],
    recall_revisions: nil,
    required: false,
    timeout_ms: 150
  ]

  # The former adapter injected from an independent store even after
  # withdrawal. The storage and candidate APIs need no extension mount.
  @impl true
  def incompatible_extensions, do: ["RelationsMemory"]

  @impl true
  def init(opts) do
    with {:ok, opts} <- Keyword.validate(opts, @options),
         true <- valid_callbacks?(opts),
         {:ok, agent} <- agent(opts[:agent_memory], opts[:focus]),
         {:ok, episodes} <- EpisodeReader.configure(opts[:episodes]),
         {:ok, keys, required} <- batch(opts, agent, episodes),
         {:ok, allowance} <- allowance(opts, keys, agent) do
      {:ok,
       %{
         authorize: bind_project(opts[:authorize], agent),
         capture: opts[:capture],
         agent_memory: agent,
         episodes: episodes,
         focus: opts[:focus],
         keys: keys,
         revisions: opts[:recall_revisions],
         required: required,
         max_bytes: allowance,
         timeout_ms: min(opts[:timeout_ms], opts[:agent_memory][:timeout_ms] || 10_000)
       }}
    else
      _ -> {:error, :invalid_continuity_configuration}
    end
  end

  # The same authored range can be promoted in two projects. Its revision
  # cannot establish permission to inherit the other project's answers.
  defp bind_project(authorize, %{
         keys: [_ | _],
         tool: %{memory: %{promotion: %{}, scope: project}}
       }) do
    fn id ->
      with {:ok, scope, epoch, revision} = grant <- authorize.(id),
           true <- SourceMemory.valid_grant?(grant) do
        {:ok, scope, Contract.sha256(JSON.encode!(["promotion", epoch, project])), revision}
      else
        _ -> :deny
      end
    end
  end

  defp bind_project(authorize, _), do: authorize

  defp valid_callbacks?(opts) do
    is_function(opts[:authorize], 1) and
      (is_nil(opts[:capture]) or SourceMemory.valid_server?(opts[:capture])) and
      ((opts[:focus] == :local and is_nil(opts[:capture])) or is_nil(opts[:focus]) or
         is_function(opts[:focus], 2)) and
      opts[:timeout_ms] in 1..10_000 and is_boolean(opts[:required])
  end

  defp agent(nil, focus) when focus != :local, do: {:ok, nil}

  defp agent(opts, focus) when is_list(opts) do
    case AgentMemory.init(opts) do
      {:ok, state} when focus == :local or not state.automatic -> {:ok, state}
      _ -> :error
    end
  end

  defp agent(_, _), do: :error

  defp batch(opts, agent, %{pins: [_ | _] = pins}) do
    if opts[:recall_keys] == [] and is_nil(opts[:recall_revisions]) and
         (is_nil(agent) or agent.keys == []) do
      check_batch(Enum.map(pins, & &1["key"]), opts[:required], Enum.map(pins, & &1["revision"]))
    end
  end

  defp batch(opts, %{keys: [_ | _] = project, required: required}, _) do
    if opts[:recall_keys] == [],
      do: check_batch(project, opts[:required] or required, opts[:recall_revisions])
  end

  defp batch(opts, _, _),
    do: check_batch(opts[:recall_keys], opts[:required], opts[:recall_revisions])

  defp check_batch(keys, required, pins) do
    if valid_keys?(keys) and (not required or keys != []) and valid_pins?(pins, keys),
      do: {:ok, keys, required}
  end

  defp valid_keys?(keys) when is_list(keys) and length(keys) <= 8 do
    Enum.uniq(keys) == keys and
      Enum.all?(keys, &(is_binary(&1) and byte_size(&1) in 1..256 and String.valid?(&1)))
  end

  defp valid_keys?(_), do: false
  defp valid_pins?(nil, _), do: true

  defp valid_pins?(pins, [_ | _] = keys) when is_list(pins) and length(pins) == length(keys),
    do: Enum.all?(pins, &(is_binary(&1) and Regex.match?(~r/\A[0-9a-f]{64}\z/, &1)))

  defp valid_pins?(_, _), do: false

  # Match Request.admission_weight/2's pessimistic one token per encoded
  # byte. A sub-byte allowance cannot fit even the framing of one citation.
  defp allowance(opts, keys, agent) do
    max_bytes = Keyword.get(opts, :max_bytes, if(keys == [], do: 2048, else: 16_384))
    max_tokens = Keyword.get(opts, :max_tokens, max_bytes)

    with true <- max_bytes in 1..65_536 and is_integer(max_tokens) and max_tokens > 0,
         {:ok, priced} <- priced_limit(opts[:max_cost_usd], opts[:input_usd_per_million]) do
      limit = Enum.min([max_bytes, max_tokens, priced, (agent && agent.max_bytes) || 65_536])
      {:ok, max(limit, 1)}
    end
  end

  defp priced_limit(nil, nil), do: {:ok, 65_536}

  defp priced_limit(cost, rate)
       when is_number(cost) and cost >= 0 and is_number(rate) and rate > 0,
       do: {:ok, floor(cost * 1_000_000 / rate)}

  defp priced_limit(_, _), do: :error

  @impl true
  def apply(harness, policy) do
    if Enum.any?(harness.applied, &(&1["module"] in [inspect(AgentMemory), inspect(__MODULE__)])) do
      raise ArgumentError, "mount Continuity once, with AgentMemory in its :agent_memory option"
    end

    harness = equip(harness, policy)
    tools = EpisodeReader.tools(policy)
    harness = if tools == [], do: harness, else: Harness.update_tools(harness, &(&1 ++ tools))

    harness
    |> protect(policy)
    |> Harness.append_hooks(prepare_next_turn: &prepare(&1, &2, policy))
  end

  # An enrolled host that can disclose an authored query must observe
  # the actual tool offer and any redactions made by later request hooks.
  defp prepare(_, ctx, %{agent_memory: %{tool: %{controls: %{automatic_search: _}}}} = policy),
    do: {:defer, &Planner.prepare(&1, ctx, policy)}

  defp prepare(request, ctx, policy), do: Planner.prepare(request, ctx, policy)

  @doc false
  @spec protect(harness :: Harness.t(), policy :: map()) :: Harness.t()
  def protect(%{compaction: {Strategy, _}} = harness, _), do: harness

  def protect(harness, policy) do
    strategy = Validation.strategy!(harness.compaction || Compaction, :compaction, Compaction)
    %{harness | compaction: {Strategy, %{strategy: strategy, policy: policy}}}
  end

  defp equip(harness, %{agent_memory: nil}), do: harness

  defp equip(harness, policy) do
    %{authorize: authorize, timeout_ms: timeout} = policy

    harness
    |> AgentMemory.equip(policy.agent_memory)
    |> Harness.append_hooks(
      before_tool_call: fn
        %{name: "agent_memory"}, %{session_id: id} ->
          # The grant may have changed while a model was choosing its tool.
          case Worker.run(fn -> authorize.(id) end, timeout) do
            {:ok, grant} ->
              if SourceMemory.valid_grant?(grant),
                do: :allow,
                else: {:deny, "memory access denied"}

            _ ->
              {:deny, "memory access unavailable"}
          end

        _, _ ->
          :allow
      end
    )
  end

  @impl true
  def describe(policy) do
    description = %{
      "capture" => not is_nil(policy.capture),
      "max_bytes" => policy.max_bytes,
      "timeout_ms" => policy.timeout_ms,
      "required" => policy.required,
      "focus" => not is_nil(policy.focus),
      "agent_memory" => policy.agent_memory && AgentMemory.describe(policy.agent_memory)
    }

    if policy.episodes do
      description
      |> Map.put("episodes", Atom.to_string(policy.episodes.mode))
      |> Map.put("relationships", not is_nil(policy.episodes.relationships))
      |> Map.put("episode_embedder", policy.episodes.embedder && policy.episodes.embedder.id)
    else
      description
    end
  end
end
