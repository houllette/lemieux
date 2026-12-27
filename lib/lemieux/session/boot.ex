defmodule Lemieux.Session.Boot do
  @moduledoc false

  alias Lemieux.Approval
  alias Lemieux.Contract
  alias Lemieux.Contribution.Runtime, as: ContributionRuntime
  alias Lemieux.Environment
  alias Lemieux.Hooks
  alias Lemieux.Input
  alias Lemieux.JobBudget
  alias Lemieux.MCP
  alias Lemieux.Prompt
  alias Lemieux.Provider
  alias Lemieux.Session.Accounting
  alias Lemieux.Session.Audit
  alias Lemieux.Session.Catalog
  alias Lemieux.Session.Configuration
  alias Lemieux.Session.Delegation
  alias Lemieux.Session.MCPServers
  alias Lemieux.Session.Prompts
  alias Lemieux.Session.Questions
  alias Lemieux.Session.Recovery
  alias Lemieux.Session.Setup
  alias Lemieux.Session.State
  alias Lemieux.Session.Subscribers
  alias Lemieux.Store
  alias Lemieux.Tool
  alias Lemieux.Transcript
  alias Lemieux.Transcript.Dedup

  # An explicitly owned agent attempt must be cancellable even while init is
  # blocked in a host store. The acquisition worker can die after queuing a
  # DynamicSupervisor start; looking up its eventual handle is too late. Watch
  # its guardian from inside the initializing child, before any host callback.
  # Guardian loss also covers acquisition timeout while the caller stays alive. This option
  # is live host authority and is never recorded or restored from transcripts.
  @doc "Binds the session's lifetime to the supplied owner when present."
  @spec own_lifetime(owner :: pid() | nil) :: :ok
  def own_lifetime(nil), do: :ok

  def own_lifetime(owner) when is_pid(owner) do
    session = self()

    spawn(fn ->
      caller = Process.monitor(owner)
      child = Process.monitor(session)

      receive do
        {:DOWN, ^caller, :process, ^owner, _} -> Process.exit(session, :kill)
        {:DOWN, ^child, :process, ^session, _} -> :ok
      end
    end)

    :ok
  end

  @doc "Claims the transcript and builds session state before starting background work."
  @spec boot(opts :: keyword()) ::
          {:ok, State.t(), {:continue, {:connect_mcp, :startup | :resume}}} | {:stop, term()}
  def boot(opts) do
    own_lifetime(Keyword.get(opts, :lifetime_owner))
    # OTP only calls terminate/2 for a supervisor shutdown when the child
    # traps exits. SessionEnd hooks are cleanup, so silently skipping them on
    # the ordinary DynamicSupervisor.terminate_child/2 path is worse than the
    # small amount of explicit shutdown handling this flag asks of GenServer.
    Process.flag(:trap_exit, true)

    case Setup.claim_transcript(opts) do
      {:ok, lock} -> boot_claimed(opts, lock)
      {:error, reason} -> {:stop, reason}
    end
  end

  # A read in the caller could precede another writer's entire lifetime.
  # Build every derived value, including the budget and next sequence, from
  # the read under this process's claim. OTP skips terminate/2 when init
  # fails, so a refused or raised initialization must release its own claim.
  defp boot_claimed(opts, lock) do
    with {:ok, entries} <-
           history(opts, Keyword.get(opts, :entries, []), opts[:expected_revision]),
         {:ok, entries} <- Dedup.expand_checked(entries),
         {:ok, state} <- build_state(opts, entries) do
      source = if entries == [] and opts[:entries] != :from_store, do: :startup, else: :resume
      {:ok, %{state | store_lock: lock}, {:continue, {:connect_mcp, source}}}
    else
      {:error, reason} ->
        Store.unlock(opts[:store], opts[:id], lock)
        {:stop, reason}
    end
  catch
    kind, reason ->
      Store.unlock(opts[:store], opts[:id], lock)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp history(_opts, entries, nil) when is_list(entries), do: {:ok, entries}

  defp history(opts, entries, expected) do
    case Store.read(opts[:store], opts[:id]) do
      {:ok, current} ->
        if is_nil(expected) or Transcript.revision(current) == expected,
          do: {:ok, current},
          else: {:error, :stale_resume}

      {:error, :not_found} when expected == {0, nil} and entries == [] ->
        {:ok, []}

      error ->
        error
    end
  end

  defp build_state(opts, entries) do
    defaults = Configuration.defaults()
    messages = Setup.messages_option(opts)
    guard = Setup.guard_option(opts)
    compaction = Setup.compaction_option(opts)
    recorded = Setup.recorded_config(entries)
    model = Setup.resolve(opts, :model, recorded, "model", nil)

    params =
      opts
      |> Setup.resolve_params(recorded)
      |> Catalog.compatible_priority_params(Keyword.fetch!(opts, :provider), model)

    supervisor = Keyword.fetch!(opts, :supervisor)
    hooks = Keyword.get(opts, :hooks, [])
    configured_tools = Setup.resolve_tools(opts, recorded)
    host_tools = Keyword.get(opts, :host_tools, [])
    local_tools = configured_tools ++ host_tools
    disabled_tools = Setup.resolve_disabled_tools(opts, recorded)
    tool_profile = Setup.resolve_tool_profile(opts, recorded)
    subscribers = Subscribers.new(Keyword.get(opts, :subscriber))

    tools =
      with :ok <- Tool.validate_all(local_tools),
           tools = Catalog.enabled_tools(local_tools, disabled_tools, tool_profile),
           :ok <- Tool.validate_all(tools) do
        {:ok, tools}
      end

    evidence_artifacts =
      Setup.validate_evidence_artifacts(Keyword.get(opts, :evidence_artifacts, []))

    with {:ok, tools} <- tools,
         {:ok, evidence_artifacts} <- evidence_artifacts,
         state = %State{
           id: Keyword.fetch!(opts, :id),
           supervisor: supervisor,
           provider: Keyword.fetch!(opts, :provider),
           provider_limiter: Recovery.admission_option(opts, supervisor),
           provider_limit_key: Keyword.get(opts, :provider_limit_key, :default),
           root_session_id: Keyword.get(opts, :root_session_id, Keyword.fetch!(opts, :id)),
           execution: Keyword.get(opts, :execution),
           recovery_enabled?: Keyword.get(opts, :recover_tools, false),
           recovery_stop: Keyword.get(opts, :recovery_stop),
           recovery_calls:
             if(Keyword.get(opts, :recover_tools, false),
               do: Transcript.unanswered_calls(entries),
               else: []
             ),
           job_budget: job_budget(opts, supervisor, entries),
           job_budget_owned?: not is_nil(opts[:job_limits]) and is_nil(opts[:job_budget]),
           store: Keyword.fetch!(opts, :store),
           request_count: Enum.count(entries, &Accounting.request?/1),
           context_window_fallback:
             Keyword.get(opts, :context_window_fallback, Provider.fallback_context_window()),
           mcp_connect_opts: Keyword.get(opts, :mcp_connect_opts, []),
           clock: Keyword.get(opts, :clock),
           mcp_grace_deadline:
             Setup.mcp_grace_deadline(
               Keyword.get(opts, :clock),
               Keyword.get(opts, :mcp_grace_ms, defaults.mcp_grace_ms)
             ),
           model: model,
           input_modalities: Setup.modalities_option(opts),
           system: Setup.resolve(opts, :system, recorded, "system", &Prompt.default/0),
           params: params,
           output_schema: Keyword.get(opts, :output_schema),
           configured_tools: configured_tools,
           host_tools: host_tools,
           # Keep the whole local catalog separately from the request catalog.
           # A disabled tool must remain available to `/tools enable`; dropping
           # it from state would turn disable into an irreversible removal.
           local_tools: local_tools,
           disabled_tools: disabled_tools,
           tools: tools,
           tool_profile: tool_profile,
           tool_timeout_ms: Setup.positive_option(opts, :tool_timeout_ms, :timer.hours(1)),
           tool_output_bytes: Setup.positive_option(opts, :tool_output_bytes, 120_000),
           provider_retry_policy: Recovery.retry_policy(Keyword.get(opts, :provider_retry, [])),
           tool_token_counter: Keyword.get(opts, :tool_token_counter),
           hooks: hooks,
           input: Input.options(opts),
           # A host seam like `:hooks`: what the loop says to the model is host
           # behaviour, so it is neither recorded nor restored. `Lemieux.Messages`
           # says what each sentence is for.
           messages: messages,
           guard: guard,
           # Attention notifications are observations and must neither block the
           # session nor overtake one another. One supervised mailbox per session
           # gives them both properties; it exits when the session does.
           attention_observer: Prompts.start_attention_observer(supervisor, hooks, self()),
           # Location, not behaviour: never restored from the transcript. A
           # conversation resumed in another checkout, or on another machine,
           # belongs where it is being run rather than at a path that may be gone.
           cwd: Keyword.get_lazy(opts, :cwd, &File.cwd!/0),
           environment: Keyword.get(opts, :environment, Environment.local()),
           mcp_servers:
             opts
             |> Setup.resolve(:mcp_servers, recorded, "mcp_servers", fn -> [] end)
             |> Enum.map(&MCP.config/1)
             |> Setup.merge_mcp_servers([]),
           # A seam, like `:hooks` — never restored and never recorded, because it
           # holds a function and a credential store rather than a description of
           # what this session is.
           mcp_auth: Keyword.get(opts, :mcp_auth),
           mcp_stdio_launcher: Keyword.get(opts, :mcp_stdio_launcher),
           mcp_transports: Keyword.get(opts, :mcp_transports, %{}),
           mcp_connections: %{},
           mcp_errors: %{},
           mcp_disabled: MapSet.new(),
           max_turns: Keyword.get(opts, :max_turns, defaults.max_turns),
           max_cost_usd: Setup.max_cost_usd(opts),
           max_requests: Setup.optional_positive_option(opts, :max_requests),
           deadline_ms: Setup.optional_positive_option(opts, :deadline_ms),
           deadline_at: Setup.deadline_at(Keyword.get(opts, :clock), opts[:deadline_ms]),
           spent_usd: Accounting.measured_spend(entries),
           request_cost_pending?: false,
           # The model's own window, or nil when nobody knows it: a status line
           # reports this, and `effective_window/1` puts the fallback beside it.
           context_window:
             Keyword.get_lazy(opts, :context_window, fn ->
               case Provider.planning_window(Keyword.fetch!(opts, :provider), model) do
                 {window, :provider} -> window
                 {_fallback, :fallback} -> nil
               end
             end),
           # Remember whether the host supplied the window. A manual value is an
           # instruction and survives a model switch; a discovered value belongs
           # to its model and has to be looked up again.
           context_window_source:
             if(Keyword.has_key?(opts, :context_window), do: :configured, else: :provider),
           compaction: %State.Compaction{
             strategy: compaction,
             auto_compaction?: Keyword.get(opts, :auto_compaction, true),
             compact_at: Keyword.get(opts, :compact_at, defaults.compact_at),
             window_cap: Keyword.get(opts, :compaction_window_cap, defaults.window_cap),
             input_token_counter: Keyword.get(opts, :input_token_counter),
             keep: Keyword.get(opts, :keep),
             keep_recent_tokens: Keyword.get(opts, :keep_recent_tokens),
             keep_attachments: Keyword.get(opts, :keep_attachments, defaults.keep_attachments),
             keep_media: Setup.keep_media_option(opts),
             stub_tool_results: Setup.stub_option(opts),
             summary_sections: Setup.boolean_option(opts, :summary_sections, false),
             summary_model: Keyword.get(opts, :summary_model),
             summary_params: Keyword.get(opts, :summary_params, []),
             summary_max_bytes: Keyword.get(opts, :summary_max_bytes, 32_768),
             price_tiers: Keyword.get(opts, :compaction_price_tiers, %{}),
             price_expected_output_tokens:
               Keyword.get(opts, :compaction_expected_output_tokens, 0),
             price_minimum_savings_usd: Keyword.get(opts, :compaction_minimum_savings_usd, 0.0),
             # The task summarising, while it is running. A session is busy for the
             # length of it: it is one more request in front of the turn somebody is
             # waiting for, not a background job.
             compacting: nil,
             # A typed context overflow before any provider progress may force one
             # compaction and retry. This is per prompt so a still-oversized tail
             # cannot create an unbounded series of paid requests.
             context_recovery_attempted?: false,
             context_recovery_reason: nil
           },
           evidence: %State.Evidence{
             level: Audit.evidence_level_option(opts),
             harness_context: opts |> Keyword.get(:harness_context, %{}) |> Contract.json(),
             correlation_ids: opts |> Keyword.get(:correlation_ids, %{}) |> Contract.json(),
             evidence_artifacts: evidence_artifacts,
             current_harness_snapshot: nil,
             current_run: nil,
             # A resumed process must not reuse a caller-supplied first-run id.
             # Terminal evidence is the durable count because it is written once
             # per accepted prompt before `:finished`.
             run_sequence: Enum.count(entries, &(&1.type == :run_evidence)),
             last_run_evidence: nil
           },
           subscribers: subscribers,
           # Newest first. Appending to a list's head is constant time and taking
           # its head is how every append finds its parent; a session that grows
           # to a thousand entries would otherwise walk the whole transcript twice
           # per entry.
           reversed_entries: Enum.reverse(entries),
           fork_origins: for(%{type: :fork, payload: %{"from" => from}} <- entries, do: from),
           transcript_writer:
             if(Keyword.get(opts, :transcript_dedup, true), do: Dedup.writer(entries)),
           next_seq: length(entries),
           recorded_config: recorded,
           turn: nil,
           turn_ref: nil,
           current_request_id: nil,
           provider_progress?: false,
           prompt_started_at: nil,
           turn_started_at: nil,
           first_delta_emitted?: false,
           task: nil,
           # A blocking lifecycle hook runs in its own task. The session remains
           # responsive while a prompt policy or stop verifier is thinking, just
           # as it does while a tool approval is parked.
           hook_task: nil,
           stop_hook_active: false,
           turns_taken: 0,
           wave: %State.Wave{
             tool_tasks: %{},
             tool_results: %{},
             tool_order: [],
             # The rest of the current wave, waiting its turn: writers one at a time
             # in execution batches. See
             # `run_tools/2`.
             tool_batches: [],
             # The last wave's fingerprint and how many times running it has come
             # back the same. See `note_wave/2`.
             last_wave: nil,
             repeats: 0
           },
           # call_id => %{from:, kind:, payload:, timer:}, for calls waiting on
           # somebody to answer.
           parked: %{},
           approval_timeout: Setup.approval_timeout_option(opts),
           approval: Approval.options(opts),
           # Newest first, like the transcript, and for the same reason.
           reversed_steers: [],
           reversed_follow_ups: [],
           subagent_groups: %{}
         },
         {:ok, runtime} <-
           ContributionRuntime.start(
             self(),
             Keyword.get(opts, :contributions, []),
             contribution_context(state)
           ) do
      {:ok, %{state | contribution_runtime: runtime}}
    end
  end

  @doc "Builds the session context made available to contribution sources."
  @spec contribution_context(state :: map()) :: map()
  def contribution_context(state),
    do: %{environment: state.environment, cwd: state.cwd, session_id: state.id}

  defp job_budget(opts, supervisor, entries) do
    case {opts[:job_budget], opts[:job_limits]} do
      {budget, _limits} when not is_nil(budget) -> budget
      {nil, nil} -> nil
      {nil, limits} when is_list(limits) -> JobBudget.mount(supervisor, entries, limits)
    end
  end

  @doc "Connects MCP servers and records the effective session configuration after boot."
  @spec continue_with(
          continuation ::
            :connect_mcp
            | :record_config
            | {:connect_mcp, :startup | :resume}
            | {:record_config, :startup | :resume},
          state :: State.t()
        ) ::
          {:noreply, State.t()}
          | {:noreply, State.t(), {:continue, {:record_config, :startup | :resume}}}
  def continue_with(:connect_mcp, state),
    do: continue_with({:connect_mcp, initial_source(state)}, state)

  def continue_with({:connect_mcp, source}, %{mcp_servers: []} = state),
    do: {:noreply, %{state | mcp_ready?: true}, {:continue, {:record_config, source}}}

  # Started here and settled in `handle_info/2`, not waited for. Connecting in
  # this callback made the session deaf for as long as its slowest server took:
  # an `npx` that had to download its package, a server waiting on somebody's
  # OAuth consent. A screen asking for a snapshot in that time gave up after
  # five seconds and reported that the session had failed to start. Each server
  # now connects in its own task, its tools join the catalog when it answers,
  # and a first prompt waits a bounded time for the rest (`:mcp_grace_ms`),
  # because the model is told what it may call in the request itself. A server
  # that is unavailable still contributes no tools and stops nothing.
  def continue_with({:connect_mcp, source}, state),
    do:
      {:noreply, MCPServers.start_mcp_connections(state, state.mcp_servers),
       {:continue, {:record_config, source}}}

  def continue_with(:record_config, state),
    do: continue_with({:record_config, initial_source(state)}, state)

  # No window notice here: one sent at start reaches nobody who would show it.
  # `Lemieux.Session.Window` sends it before the first request instead.
  def continue_with({:record_config, source}, state) do
    state =
      state
      |> Setup.answer_lost_calls()
      |> Setup.record_config()
      |> Questions.restore()
      |> Delegation.open(source)

    hooks = state.hooks
    context = Prompts.hook_context(state)

    {:noreply,
     Prompts.observe_async(state, fn -> Hooks.session_start(hooks, source, context) end)}
  end

  defp initial_source(%{reversed_entries: []}), do: :startup
  defp initial_source(_state), do: :resume
end
