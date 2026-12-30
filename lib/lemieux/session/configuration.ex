defmodule Lemieux.Session.Configuration do
  @moduledoc false

  # The writer, the public queries hosts use on resume and the documented
  # defaults must agree. Keep this module dependency-free so interpolating
  # defaults in docs never gives a session a compile-time edge into the loop.
  # A command that passed its default tools when resuming a restricted
  # session silently gave the session all of them back.
  @restored ~w(model system tools disabled_tools mcp_servers params reasoning_effort)a

  # Location and authority belong to the current host. Session identity
  # isn't configuration either: recording the root id made a fork record
  # a configuration change even when it inherited the whole configuration.
  @recorded_only ~w(cwd tool_profile harness_assembly)a
  @configuration @restored ++ @recorded_only

  @doc "Lists the settings restored from a recorded session."
  @spec restored_keys() :: [atom()]
  def restored_keys, do: @restored

  @doc "Lists the keys that belong in a session configuration record."
  @spec configuration_keys() :: [atom()]
  def configuration_keys, do: @configuration

  @doc "Returns the session defaults used during setup."
  @spec defaults() :: map()
  def defaults do
    %{
      # Repeat detection catches loops. Fifty requests was too short for
      # real read-heavy tasks even when the agent never repeated a call.
      max_turns: 400,

      # Leave room for the summary request itself. Beyond a couple hundred
      # thousand tokens even a million-token model grows slow and expensive.
      compact_at: 0.8,
      window_cap: 200_000,

      # Keep recent attachments and shed older tool output in batches, so
      # the provider's cached prefix needn't change with every new result.
      keep_attachments: 3,
      keep_media: 4,
      stub_tool_results: [keep: 40, batch: 20, min_bytes: 4_096],

      # The first prompt waits a bounded time for servers still connecting.
      mcp_grace_ms: 15_000,
      approval_timeout: :timer.minutes(5)
    }
  end

  @doc "Build the session option reference from the same defaults used at startup."
  @spec start_options_doc() :: String.t()
  def start_options_doc do
    defaults = defaults()

    """
    Starts a session.

    ## Options

      * `:provider` — required, a `Lemieux.Provider`.
      * `:store` — required, a `Lemieux.Store`.
      * `:model` — a `req_llm` model specification. Required for a new session;
        a resumed one takes it from the transcript unless it is passed.
      * `:id` — the session id, defaulting to a fresh `Lemieux.ID`. A host that
        has its own identifiers passes one.
      * `:supervisor` — the mounted `Lemieux.Supervisor`'s name.
      * `:hibernate_after` — after this many milliseconds without a message,
        OTP compacts the session heap. Defaults to 60,000. The next message
        wakes the session, including a provider response or a deadline.
        Use `:infinity` to avoid the extra collections on sleep and wake.
      * `:subscriber` — a pid or list of pids to send events to, or `nil`.
      * `:system` — the system prompt, defaulting to `Lemieux.Prompt.default/0`.
      * `:params` — generation parameters passed through to the provider.
      * `:output_schema` — an optional req_llm structured-output schema for
        validated final results. This executable host choice is not restored.
      * `:job_limits` — optional `max_requests:` and `max_cost_usd:` ceilings
        shared by this root, its children, auxiliary requests and paid tools.
        A root continues checkpointing an existing ledger when resumed, even
        without limits. Only ceilings supplied by the current host apply.
      * `:job_budget` — a host-owned `Lemieux.JobBudget` ledger shared with this
        session. Children inherit it; executable ledger references are never restored.
      * `:reasoning_effort` — an explicit reasoning effort, as a string, or nil
        to use the model's default. Recorded and restored independently from the
        rest of `:params` because it can be changed interactively.
      * `:entries` — a transcript supplied by the host. For ordinary resume
        use `Lemieux.resume_session/1`, which reads under the writer claim.
      * `:expected_revision` — if supplied, read the store under the writer
        claim and use that history only if its `Lemieux.Transcript.revision/1`
        still matches. A fresh session can require an empty history with
        `{0, nil}`. A mismatch returns `{:error, :stale_resume}`.
      * `:tools` — the tools the model may call, defaulting to
        `Lemieux.Tools.default/0`. A host that wants the model able to delegate
        builds a `Lemieux.Subagent.Delegate` and passes it here; it is the one
        tool that is never restored, and the tool's documentation says why.
      * `:host_tools` — runtime tools appended by the current host. They are
        validated and governed like configured tools, but are neither recorded
        nor restored; the current host must re-supply them. Use this for
        ephemeral capabilities such as an allowlisted content loader.
      * `:disabled_tools` — names from the available catalog to withhold from
        future requests. Recorded and restored so a resume cannot silently
        widen the session's capabilities.
      * `:tool_profile` — a host-resolved `Lemieux.Tool.Profile` or JSON map.
        Its allowlist narrows local and MCP catalogs; shared profiles leave
        dangerous opt-in tools such as `elixir` off unless explicitly named.
        The profile and `enabled_by` evidence are recorded, but authority is
        never restored from a transcript: the current host must pass it again.
      * `:tool_timeout_ms` — host maximum for any one tool task. Descriptor
        deadlines may be lower. Defaults to one hour, which is what lets a
        `delegate` call wait for a fan-out that runs for tens of minutes; a
        tool that names a shorter deadline in its descriptor keeps it. Each
        tool is told the deadline it actually got as `deadline_ms` in its
        context, so one that waits on something else can hand that something
        a shorter clock.
      * `:contributions` — runtime `Lemieux.Contribution` sources for provider-free
        status and local commands. Namespaces are unique; callbacks and observers
        are current host code and are never restored from the transcript.
      * `:ingress` — runtime `{module, state}` implementing `Lemieux.Ingress`; never restored.
      * `:input_capture_bytes` and `:input_capture_ttl_ms` — opt-in, bounded original-input
        capture for native hooks (`Lemieux.Input`); default capture is disabled.
      * `:approval_mode`, `:approval_ttl_ms` and `:approval_context` — opt-in scoped
        resolution (`Lemieux.Approval`); legacy resolution remains the default.
      * `:approval_timeout` — how long a parked approval, `ask_user` question or
        MCP elicitation waits, or `:infinity` for a host where somebody is
        always there to answer eventually. Defaults to
        #{div(defaults.approval_timeout, :timer.minutes(1))} minutes. The tool's
        own deadline is paused while it is parked. A person taking three
        minutes over an approval must not find the call already timed out when
        they say yes.
      * `:tool_output_bytes` — host maximum for model text and structured audit
        evidence from one tool. Descriptor limits may be lower. Defaults to
        120,000 bytes; `bash` bounds itself at 30,000 and `read` at 60,000
        regardless, so the default mostly decides how much a `delegate` call
        may bring back — three investigations at 32 KiB each, with their
        envelopes.
      * `:provider_retry` — how a failed request is retried when the failure is
        one the provider may not repeat: an HTTP 5xx, an overload, a rate limit,
        or a stream that went quiet. A keyword list with `:max_attempts` (6),
        `:base_delay_ms` (2,000, doubling per attempt), `:max_delay_ms`
        (60,000) and `:after_output` (true). A provider's Retry-After takes
        precedence over backoff. If it exceeds `:max_delay_ms`, the turn ends
        with the provider's wait hint. `false` turns automatic retry off. A request that had already
        produced output is retried too, because nothing it produced has run:
        tool calls only run once a response is complete, so the partial answer
        is kept on the transcript as a record, marked partial and never sent,
        and the request is sent again without it. `after_output: false` keeps
        the older rule that such a request ends the turn. Quota and
        authentication failures are never retried: waiting does not refill an
        account or fix a key. `retry/1` is the manual path for a failure that
        outlasted the attempts. Retries consume request and turn limits. If
        those limits or the cost budget cannot admit another attempt, the
        original provider error ends the turn without backoff. Preparation runs
        again with `context.retry` set to its retry note. Hosts with an
        external retry scheduler should set `provider_retry: false`; this
        policy is independent of retries configured inside the provider.
      * `:tool_token_counter` — optional `(model, serialized_catalog) ->
        {:ok, tokenizer, count}` callback. When supplied, exact catalog token
        measurements join the request snapshot; otherwise count/tokenizer stay
        explicitly unknown rather than being guessed.
      * `:messages` — the module the loop's own sentences to the model come
        from: tool denials, timeouts, the catalog notice, why the work stopped.
        Defaults to `Lemieux.Messages`, which says what each one is for. Host
        behaviour like `:hooks`: neither recorded nor restored.
      * `:compaction` — how the elder conversation is summarised: a module
        implementing `Lemieux.Compaction`, or `{module, state}`. Defaults to
        `Lemieux.Compaction`. The module decides where to cut, what the
        summariser is asked and how its answer is put in front of later
        requests; *when* stays here — the threshold, `compact/2` and a
        provider's context-limit refusal all fire only between turns. Neither
        recorded nor restored.
      * `:guard` — what decides, after each round of tool calls, whether the
        loop goes on: a module implementing `Lemieux.Session.Guard`, or
        `{module, state}`. The default stops a round that has come back the
        same three times, reviews suspected cycles within the remaining
        budget and enforces `:max_turns`. Neither recorded nor restored.
      * `:hooks` — policy, see `Lemieux.Hooks`.
      * `:cwd` — the directory tools run in, defaulting to the current one.
      * `:environment` — the `Lemieux.Environment` used by bundled tools,
        defaulting to `Lemieux.Environment.Local`. The default is deliberate
        where the tools' own fallback was not: a library that ran nowhere until
        told where would fail every first embedding, and a session's location
        is the host's to choose, not to forget. Below this option nothing
        assumes the local machine — `Lemieux.Environment.from_context/1` and
        `Lemieux.Background.start/1` raise without one — and the harness
        snapshot records which environment was in force, so an audit can see
        when a host left the choice to the default. Host-owned executable
        configuration is neither recorded nor restored.
      * `:mcp_servers` — the MCP servers to connect once the session is up, as
        the configuration maps `Lemieux.MCP.config/1` normalises. Recorded and
        restored like `:tools`; `add_mcp_servers/2` adds to a running session.
      * `:mcp_auth` — a `Lemieux.MCP.Auth` deciding how this host authorizes
        against a server that answers with an OAuth challenge, or `nil` to stop
        at the challenge and report it. A seam like `:hooks`: it holds a
        credential store and a redirect function, so it is neither recorded
        nor restored, and a resumed session gets the resuming host's.
      * `:clock` — where the session's timers and deadlines come from: tool
        deadlines, approval and question timeouts, the MCP startup grace, and
        provider- and summary-retry backoff. A `Lemieux.Clock`; `nil` (the
        default) is the real one. A test passes a `Lemieux.Clock.Manual` and
        moves time itself, so a busy machine cannot make a deadline fire early
        or late.
      * `:evidence` — how much of its own audit record the session writes.
        `:full` (the default) records every request's prompt, tool schemas and
        catalog, a harness snapshot per run and a terminal evidence manifest.
        `:digests` keeps request snapshots' digests, sizes, entry ids and
        parameters but not the prompt text or schemas. `:off` also writes no
        harness snapshots or run evidence; reflection and harness verification
        then have nothing to read.
      * `:transcript_dedup` — `true` (the default) to write each large value
        a request or harness snapshot repeats — the system prompt, the tool
        schemas and catalog — once, and refer to it afterwards; see
        `Lemieux.Transcript.Dedup`. `false` for a host whose own readers see
        its store's entries without going through `Lemieux.Transcript.expand/1`.
      * `:mcp_transports` — optional map from a transport name to a module
        implementing `Lemieux.MCP.Transport`, merged over `Lemieux.MCP.transports/0`
        so a host can add or replace a transport without editing the library.
        Neither recorded nor restored: a module name means nothing in a host
        that lacks the module.
      * `:mcp_stdio_launcher` — optional host-owned function receiving
        `(command, args, env, cwd)` and returning `{:ok, port}` or
        `{:ok, %{port: port, close: close_fun}}` for stdio MCP servers. It is
        neither recorded nor restored. A sandboxing host uses this seam to own
        executable lookup, environment filtering, mounts, network policy,
        stderr bounds and process termination.
      * `:mcp_connect_opts` — extra options passed to `Lemieux.MCP.connect_report/2`
        for every server this session connects, after the session's own. A
        host passes `interactive_auth: false` here to have a server that needs
        somebody's OAuth consent reported as `:needs_auth` instead of waited on.
      * `:mcp_grace_ms` — how long a prompt that arrives while startup MCP
        connections are still running waits for them before its first request
        goes without their tools, measured from when the session started.
        Defaults to #{defaults.mcp_grace_ms}. `:infinity` always waits, which is what a session
        did before servers connected in the background. Servers connect off
        the session process either way, so it answers snapshots and cancels
        while they do.
      * `:transcript_lock` — whether the session claims its transcript through
        `Lemieux.Store.lock/2`, so a second session on the same id — another
        terminal resuming it — is refused instead of interleaving its writes.
        Defaults to true; a store that does not implement locking is
        unaffected. `start_session/1` returns
        `{:error, {:session_locked, holder}}` when the claim is refused, where
        `holder` is `%{host: String.t(), os_pid: String.t() | nil,
        process: String.t() | nil, since: String.t() | nil, path: String.t()}` —
        who holds it, since when, and the lock file to delete if that process
        is gone.
      * `:max_requests` — optional positive session-wide limit over direct provider
        requests, including retries, compaction and restored requests. Independent of prices.
        Hosts must resupply this execution policy when resuming a transcript.
      * `:time_limit_at_ms` — optional hard cutoff in Unix milliseconds. The
        session cancels work at the cutoff and refuses further prompts with
        `:deadline_exceeded`. Resupply the original instant and request limit
        on resume. The host decides how to persist these limits.
      * `:deadline_ms` — how long the host gives this session, in milliseconds
        from when it starts (or resumes), measured on `:clock`. The session
        does not stop at it: the host that set it does, as
        `Lemieux.Agent.Session` cancels at its own `timeout_ms`, which it passes
        here. It is what `budget/1` reports as `time_left_ms`, so that the model
        can be told how long it has (`Lemieux.Extensions.Budget`); a model told
        nothing about a deadline worked as though it had none, and a benchmark
        task ended at its limit with a passing model in the wrong place (#35).
        Recorded with the run's other limits; like them, resupply it on resume.
      * `:max_turns` — how many model requests one prompt may take before the
        session stops on its own. Defaults to #{defaults.max_turns}.
      * `:max_cost_usd` — maximum measured plus estimated provider and native
        tool spend for the whole session. A provider request that would exceed it
        ends the turn with `{:budget, payload}`; a tool call that would exceed it
        becomes a budget-denied tool result. Unknown pricing also stops rather
        than being treated as free. Disabled by default.
      * `:context_window` — how many tokens this model's window holds. Asked of
        the provider when not given, and `nil` when even it does not know. A
        window the provider reports serving after an answer
        (`{:context_window, tokens}`, a local Ollama daemon's) replaces an
        asked one and bounds a given one: compaction never plans past what
        the server keeps.
      * `:context_window_fallback` — the window automatic compaction sizes
        itself against when `:context_window` is `nil`. Defaults to
        `Lemieux.Provider.fallback_context_window/0`, a common window, so an
        unknown model still compacts rather than running until the provider
        refuses; `nil` keeps compaction off for such a model. A model whose
        refusal states its window (see
        `Lemieux.Provider.Error.stated_context_window/1`) is sized against that
        from then on. `{:context_window_unknown, _}` says when the fallback is
        in use.
      * `:provider_limiter` — provider admission, as `{module, ref}` where the
        module implements `Lemieux.Provider.Admission`. Defaults to what the
        mount registered, `Lemieux.ProviderLimiter` unless the host chose
        otherwise; a bare pid or name means that limiter. Pass the same value to
        several runtimes when they share one credential/rate domain, or `nil` to
        disable admission.
      * `:provider_limit_key` — the rate-domain key, or a function from
        `(provider, model)` to a key. The default separates provider modules,
        provider names, and models inside this runtime.
      * `:root_session_id` — the root whose requests share fair admission. Child
        sessions inherit their parent's root id; ordinary sessions use their id.
        It also marks delegation: a session whose root id names another session
        is treated as a delegated subagent, so its Claude Code `SessionStart`
        hook commands do not run (`Lemieux.Hooks.session_start/3`). Leave it
        unset, or the session's own id, on a top-level session; to put several
        sessions in one rate domain, give them the same `:provider_limit_key`
        instead.
      * `:harness_context` — JSON-shaped host identifiers for resolved assets,
        hook/workflow/environment/sandbox profiles, and optional extensions.
        Executable hooks and environments remain separate runtime seams.
      * `:correlation_ids` — opaque host correlation ids copied to snapshots and
        run evidence. They are integrity-protected but excluded from the
        behavior digest. Lemieux always supplies session/root/run ids.
      * `:evidence_artifacts` — caller-authorized digest-bearing artifact
        references to attach to terminal run evidence. Lemieux never resolves
        their locators.
      * `:auto_compaction` — whether automatic threshold, price, advice or
        context-error compaction can start. Defaults to true; explicit
        `Session.compact/2` remains available when false.
      * `:compact_at` — the fraction of the window at which to compact the
        prepared request, or `nil` to disable the threshold. Defaults to #{defaults.compact_at}.
      * `:compaction_window_cap` — the most tokens of any window the threshold
        and the default retained tail are sized against. Defaults to
        #{defaults.window_cap}, so a model with a million-token window compacts at
        #{round(defaults.window_cap * defaults.compact_at)} tokens rather than at 800,000:
        long before a window that size fills, the model is slower, dearer and
        worse at finding what matters in it. `nil` uses the whole window.
      * `:input_token_counter` — an optional bounded function from a prepared
        `Lemieux.Request` to `{:ok, tokens}` or `:unknown`. Without one, the
        preflight projects from provider usage and encoded request size.
      * `:keep` — roughly what fraction of the conversation compaction keeps,
        by entry count. See `Lemieux.Compaction.plan/2`.
      * `:keep_recent_tokens` — estimated token target for the retained
        conversation. Takes precedence over `:keep` with the shipped strategy.
        When neither is set, the shipped plan sizes the retained tail from the
        capped window it is handed (see `Lemieux.Compaction.plan/2`), which is
        what lets a single prompt followed by a long run of tool calls be
        compacted at all.
      * `:stub_tool_results` — how old tool output is left out of requests;
        see `Lemieux.Compaction.applied/2`. Defaults to stubbing results older
        than the newest #{defaults.stub_tool_results[:keep]},
        #{defaults.stub_tool_results[:batch]} at a time, when their
        output exceeds #{defaults.stub_tool_results[:min_bytes]} bytes; `false` sends every result
        whole until compaction.
      * `:keep_attachments` — how many `@`-reference-carrying prompts keep their
        attachments in the request, newest first. Defaults to
        #{defaults.keep_attachments}; `:all` never sheds. See
        `Lemieux.Compaction.applied/2`.
      * `:keep_media` — how many image- or document-carrying tool results keep
        their attachments in the request, newest first, shed #{defaults.keep_media} at a
        time so a cached prefix changes once per #{defaults.keep_media} new images.
        Defaults to #{defaults.keep_media}; `:all` never sheds. See
        `Lemieux.Compaction.applied/2`.
      * `:input_modalities` — what the model can be shown besides text, as
        the model catalog names it (`[:text, :image, :pdf]`), overriding the
        provider's answer. Tools attach images and PDFs only for a model known to
        read them (`Lemieux.Tool.Attachment`), and the provider is asked again
        on every call because the model can change; a host serving a local
        vision model the catalog has never heard of says so here.
      * `:summary_sections` — ask the summariser for structured `open work`,
        `dependencies`, `decisions` and `verification debt` sections, and
        record what it wrote. Defaults to `false` in the library. The
        `lmx` host enables it by default.
      * `:summary_model` and `:summary_params` — optional model and generation
        parameters for the summarizing request, using the same provider route.
        If an automatic summary hits its length limit, it can retry once with
        a shorter writing target when provider retries are enabled. Both
        attempts count against request and cost budgets.
      * `:summary_max_bytes` — maximum accepted summary size. Defaults to 32768;
        an overlong answer leaves the full transcript intact.
      * `:compaction_price_tiers` — a map from resolved model name to price
        bands (`Lemieux.Compaction.Price`). A profitable move below a price
        cliff can trigger compaction before the window threshold. The library
        defaults to an empty map. The `lmx` host selects `:auto` to ask the
        provider for bands on each prepared request.
      * `:compaction_expected_output_tokens` and
        `:compaction_minimum_savings_usd` — conservative inputs to that price
        decision. Defaults to zero expected output and positive net savings.
    """
  end
end
