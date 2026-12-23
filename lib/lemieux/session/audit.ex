defmodule Lemieux.Session.Audit do
  @moduledoc false

  require Logger

  alias Lemieux.Attribution
  alias Lemieux.Contract
  alias Lemieux.Environment
  alias Lemieux.Evidence.Run, as: RunEvidence
  alias Lemieux.Harness.Snapshot, as: HarnessSnapshot
  alias Lemieux.Hooks
  alias Lemieux.Input
  alias Lemieux.Request
  alias Lemieux.Session.Aside
  alias Lemieux.Session.Catalog
  alias Lemieux.Session.Compacting
  alias Lemieux.Session.Core
  alias Lemieux.Session.Instrumentation
  alias Lemieux.Session.Requests
  alias Lemieux.Session.State
  alias Lemieux.Tool.Profile

  @doc "Merges request-specific capture options with the current harness evidence."
  @spec request_snapshot_opts(state :: State.t(), extra :: keyword()) :: keyword()
  def request_snapshot_opts(state, extra) do
    harness = state.evidence.current_harness_snapshot
    # Projection/compaction may omit the triggering input from the model view.
    # Request initiation is a fact of the full transcript, not that projection.
    input = Attribution.input_metadata(state.reversed_entries)

    Keyword.merge(
      [
        kind: request_kind(state),
        extension_source: input["source"],
        extension_turn_category: input["category"],
        catalog: Catalog.tool_catalog(state),
        tool_owners: get_in(state.evidence.harness_context, ["extensions", "applied"]) || [],
        tool_profile: Profile.snapshot(state.tool_profile),
        token_counter: state.tool_token_counter,
        harness_snapshot_id: harness && harness.id,
        harness_snapshot_sha256: harness && harness.semantic_sha256,
        evidence: state.evidence.level
      ],
      extra
    )
  end

  @doc "Validates the requested evidence level, defaulting to full capture."
  @spec evidence_level_option(opts :: keyword()) :: :full | :digests | :off
  def evidence_level_option(opts) do
    case Keyword.get(opts, :evidence, :full) do
      level when level in [:full, :digests, :off] ->
        level

      other ->
        raise ArgumentError, ":evidence must be :full, :digests or :off, got: #{inspect(other)}"
    end
  end

  @doc "Records the effective request harness when its snapshot has changed."
  @spec prepare_harness_snapshot(
          state :: State.t(),
          request :: Lemieux.Request.t(),
          projection :: Lemieux.Tool.Descriptor.projection() | nil
        ) :: State.t()
  def prepare_harness_snapshot(state, request, projection \\ nil) do
    state = remember_pending_request(state, request)
    context = state.evidence.harness_context
    correlations = current_correlations(state)

    attrs =
      HarnessSnapshot.request_attributes(request,
        tool_projection: projection,
        resolved_assets: Map.get(context, "resolved_assets", []),
        context_limits: %{
          "context_window" => state.context_window,
          "max_turns" => state.max_turns,
          "max_requests" => state.max_requests,
          "deadline_ms" => state.deadline_ms,
          "max_cost_usd" => state.max_cost_usd,
          "tool_timeout_ms" => state.tool_timeout_ms,
          "tool_output_bytes" => state.tool_output_bytes
        },
        tool_profile: Profile.snapshot(state.tool_profile),
        hooks: Map.get(context, "hooks", %{"configured" => state.hooks != []}),
        workflow:
          Map.put(
            Map.get(context, "workflow", %{}),
            "provider_retry",
            retry_policy_snapshot(state.provider_retry_policy)
          ),
        compaction: %{
          "auto_compaction" => state.compaction.auto_compaction?,
          "compact_at" => state.compaction.compact_at,
          "keep" => state.compaction.keep,
          "keep_attachments" => Contract.json(state.compaction.keep_attachments),
          "summary_sections" => state.compaction.summary_sections
        },
        # The module, never its state: a container handle or a remote
        # workspace's credentials may live in the state, and the snapshot is
        # what says which environment was in force. The host's own map goes
        # over it, so a host that describes its sandbox more fully still can.
        environment_context:
          Map.merge(
            %{"module" => Environment.name(state.environment)},
            Map.get(context, "environment_context", %{})
          ),
        sandbox_profile: Map.get(context, "sandbox_profile", %{}),
        correlations: correlations,
        extensions: Map.get(context, "extensions", %{})
      )

    current = state.evidence.current_harness_snapshot

    # Compare only immutable, freshly projected inputs. Hooks can replace a
    # tool while retaining its name, or change a policy between two calls.
    # A miss still takes the normal validation and digest path below.
    if current &&
         Map.drop(
           HarnessSnapshot.to_map(current),
           ~w(schema_version id semantic_sha256 manifest_sha256)
         ) === attrs do
      state
    else
      {:ok, snapshot} = HarnessSnapshot.new(attrs)
      record_harness_snapshot(state, snapshot)
    end
  end

  # Describe the effective session policy, never the caller's claim about it.
  # A classifier is host code: record its presence, not its closure or state.
  defp retry_policy_snapshot(nil), do: %{"enabled" => false}

  defp retry_policy_snapshot(policy) do
    policy
    |> Map.take([:max_attempts, :base_delay_ms, :max_delay_ms, :after_output])
    |> Contract.json()
    |> Map.put("enabled", true)
    |> Map.put("classifier", if(is_nil(policy.classify), do: "default", else: "host"))
  end

  # A long tool loop sends many requests under one unchanged harness, and each
  # used to write its own copy of the tool descriptors — a quarter of a real
  # transcript. The run's snapshot stands for every request it describes, so
  # an identical one is not written again: same behavior digest, same
  # correlations. The run resets it, so every prompt still records the harness
  # it ran under, and the request snapshots name the one in force.
  defp record_harness_snapshot(state, snapshot) do
    cond do
      unchanged_harness?(state.evidence.current_harness_snapshot, snapshot) ->
        state

      # Kept in memory, because request snapshots name it, but not written.
      state.evidence.level == :off ->
        Core.put_evidence(state, :current_harness_snapshot, snapshot)

      true ->
        state
        |> Core.put_evidence(:current_harness_snapshot, snapshot)
        |> Core.append({:harness_snapshot, HarnessSnapshot.to_map(snapshot), nil})
        |> Core.emit({:harness_snapshot, snapshot})
    end
  end

  defp unchanged_harness?(
         %HarnessSnapshot{semantic_sha256: digest, correlations: correlations},
         %HarnessSnapshot{semantic_sha256: digest, correlations: correlations}
       ),
       do: true

  defp unchanged_harness?(_current, _snapshot), do: false

  defp current_correlations(%{evidence: %{current_run: %{correlations: correlations}}}),
    do: correlations

  defp current_correlations(state), do: state.evidence.correlation_ids

  @doc "Holds the original request so hook changes can be attributed to the current run."
  @spec remember_pending_request(state :: State.t(), request :: Lemieux.Request.t()) :: State.t()
  def remember_pending_request(%{evidence: %{current_run: run}} = state, %Request{} = request)
      when is_map(run),
      do: Core.put_evidence(state, :current_run, Map.put(run, :pending_request, request))

  def remember_pending_request(state, %Request{}), do: state

  @doc "Records how a request hook changed the pending provider input."
  @spec note_request_hook_outcome(state :: State.t(), request :: Lemieux.Request.t()) :: State.t()
  def note_request_hook_outcome(
        %{evidence: %{current_run: %{pending_request: %Request{} = original} = run}} = state,
        %Request{} = effective
      ) do
    ordinal = run.request_ordinal + 1
    changed_fields = changed_request_fields(original, effective)

    outcome = %{
      "stage" => "prepare_next_turn",
      "request_ordinal" => ordinal,
      "outcome" => if(changed_fields == [], do: "allowed", else: "rewritten"),
      "changed_fields" => changed_fields
    }

    outcomes =
      if Hooks.registered?(state.hooks, :prepare_next_turn),
        do: run.hook_outcomes ++ [outcome],
        else: run.hook_outcomes

    Core.put_evidence(state, :current_run, %{
      run
      | request_ordinal: ordinal,
        hook_outcomes: outcomes
    })
  end

  def note_request_hook_outcome(state, %Request{}), do: state

  @doc "Records a failed request hook in the current run's evidence."
  @spec note_request_hook_failure(state :: State.t(), reason :: term()) :: State.t()
  def note_request_hook_failure(%{evidence: %{current_run: run}} = state, reason)
      when is_map(run) do
    outcome = %{
      "stage" => "prepare_next_turn",
      "request_ordinal" => run.request_ordinal + 1,
      "outcome" => hook_failure_outcome(reason),
      "changed_fields" => []
    }

    Core.put_evidence(state, :current_run, %{run | hook_outcomes: run.hook_outcomes ++ [outcome]})
  end

  def note_request_hook_failure(state, _reason), do: state

  defp hook_failure_outcome({:denied, _reason}), do: "denied"
  defp hook_failure_outcome(_reason), do: "failed"

  defp changed_request_fields(original, effective) do
    ~w(model system entries tools params output_schema)a
    |> Enum.filter(&(Map.fetch!(original, &1) != Map.fetch!(effective, &1)))
    |> Enum.map(&Atom.to_string/1)
  end

  # The kind an aside asked to be recorded under; `:turn` for everything the
  # loop starts on its own. Compaction passes its own.
  defp request_kind(%{aside: %Aside{kind: kind}}), do: kind
  defp request_kind(_state), do: :turn

  @doc "Closes the run evidence and clears transient input at the end of the turn."
  @spec finalize_run(state :: State.t(), stop_reason :: term()) :: State.t()
  def finalize_run(%{evidence: %{current_run: nil}} = state, _stop_reason),
    do: Input.clear(%{state | aside: nil})

  # At `:off` a run leaves no manifest; it only ends.
  def finalize_run(%{evidence: %{level: :off}} = state, _stop_reason),
    do:
      state
      |> Core.put_evidence(:current_run, nil)
      |> Map.put(:aside, nil)
      |> Input.clear()

  def finalize_run(state, stop_reason) do
    state = ensure_harness_snapshot(state)
    run = state.evidence.current_run
    # The session stores newest first. Only the current run belongs in
    # this manifest, even after resuming a very long transcript.
    run_entries =
      state.reversed_entries |> Enum.take(state.next_seq - run.start_seq) |> Enum.reverse()

    latency_ms = max(System.monotonic_time(:millisecond) - run.started_at, 0)

    attrs = %{
      id: run.id,
      model: state.model,
      stop_reason: stop_reason,
      correlations: run.correlations,
      scope: Map.take(run.correlations, ~w(tenant_id project_id task_id)),
      # The session built and validated this immutable snapshot itself.
      # Hand the run its committed reference. Run.from_entries still verifies
      # both digests when a caller supplies an external snapshot.
      harness_snapshot: RunEvidence.snapshot_reference(state.evidence.current_harness_snapshot),
      artifacts: state.evidence.evidence_artifacts,
      hook_outcomes: run.hook_outcomes,
      extensions: %{
        "accounting" =>
          Attribution.accounting(
            run_entries,
            get_in(state.evidence.harness_context, ["extensions", "applied"]) || []
          ),
        "activity" => Attribution.activity(run_entries)
      },
      latency_ms: latency_ms,
      sandbox_completeness:
        Map.get(state.evidence.harness_context, "sandbox_completeness", "unknown")
    }

    case RunEvidence.from_entries(run_entries, attrs) do
      {:ok, evidence} ->
        state
        |> Core.put_evidence(:last_run_evidence, evidence)
        |> Core.put_evidence(:current_run, nil)
        |> Map.put(:aside, nil)
        |> Input.clear()
        |> Core.append({:run_evidence, RunEvidence.to_map(evidence), nil})
        |> Core.emit({:run_evidence, evidence})

      # The work is done by now; only its record failed. Raising here crashed a
      # session that had just finished a prompt successfully, taking whatever
      # the person was about to ask next with it. The failure is logged,
      # announced, and recorded as a degraded manifest in the manifest's place,
      # which also keeps the next run's id from repeating this one's.
      {:error, reason} ->
        Logger.warning(
          "lemieux: could not build terminal run evidence for session #{state.id}: " <>
            inspect(reason)
        )

        state
        |> Core.put_evidence(:current_run, nil)
        |> Map.put(:aside, nil)
        |> Input.clear()
        |> Core.append(
          {:run_evidence,
           %{
             "degraded" => true,
             "run_id" => run.id,
             "stop_reason" =>
               stop_reason |> Instrumentation.telemetry_stop_reason() |> Atom.to_string(),
             "reason" => inspect(reason)
           }, nil}
        )
        |> Core.emit({:run_evidence_failed, %{run_id: run.id, reason: reason}})
    end
  end

  @doc "Ensures the current run has a harness snapshot when evidence is enabled."
  @spec ensure_harness_snapshot(state :: State.t()) :: State.t()
  def ensure_harness_snapshot(%{evidence: %{current_run: nil}} = state), do: state

  def ensure_harness_snapshot(
        %{evidence: %{current_harness_snapshot: %HarnessSnapshot{}}} = state
      ),
      do: state

  def ensure_harness_snapshot(
        %{evidence: %{current_run: %{pending_request: %Request{} = request}}} = state
      ),
      do: prepare_harness_snapshot(state, request)

  def ensure_harness_snapshot(state),
    do: prepare_harness_snapshot(state, fallback_request(state))

  defp fallback_request(state) do
    entries = Core.behavior_entries(state)
    {system, sendable, audit} = Compacting.render(state, entries, Requests.request_opts(state))

    %Request{
      model: state.model,
      context: audit,
      system: system,
      entries: sendable,
      tools: state.tools,
      params: state.params,
      output_schema: state.output_schema
    }
  end
end
