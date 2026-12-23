defmodule Lemieux.CLI.Learning.Loop do
  @moduledoc """
  The first-party host's bounded ordinary-use experience and refinement lane.

  Scoped observations enter ordinary requests as untrusted hypotheses. A
  captured verification failure can trigger a fixed isolated experiment within
  the existing finite whole-job allowance. Supported text guidance is temporary;
  persistent activation and new asset kinds retain their qualification gates.
  Unsupported policy, unknown usage, unavailable isolation and small allowances
  abstain. No timer, scheduler or background inference is installed.

  Settings and undo are re-read at every request, including resume. Undo blocks
  the last selected lessons and restores the next request's exact base prompt;
  it cannot retract context already sent to a provider. Immutable exposure
  receipts survive undo. Embedders do not acquire this host extension implicitly.
  """
  @behaviour Lemieux.Extension
  @behaviour Lemieux.Contribution
  import Kernel, except: [apply: 2, inspect: 2]
  alias Lemieux.Benchmark.Corpus.Exposure
  alias Lemieux.CLI.Learning.CapturedLesson
  alias Lemieux.CLI.Learning.Delivery
  alias Lemieux.CLI.Learning.Journal
  alias Lemieux.CLI.Learning.Observation
  alias Lemieux.CLI.Learning.RefinementLesson
  alias Lemieux.CLI.Learning.Retention
  alias Lemieux.CLI.Learning.TaskLocal
  alias Lemieux.CLI.Runtime.ImplicitSandbox
  alias Lemieux.Contract
  alias Lemieux.Contribution
  alias Lemieux.Entry
  alias Lemieux.Environment
  alias Lemieux.Extensions.Capture
  alias Lemieux.Extensions.Capture.Inputs
  alias Lemieux.Extensions.Capture.Storage
  alias Lemieux.Harness
  alias Lemieux.Hooks
  alias Lemieux.Learning.Experience.Lessons
  alias Lemieux.Learning.Experience.Lessons.File, as: LessonFiles
  alias Lemieux.Learning.Experience.Retrieval
  alias Lemieux.Learning.Promotion.Policy
  alias Lemieux.RepositoryContext.Worker
  alias Lemieux.Session
  alias Lemieux.Tool
  alias Lemieux.Transcript

  @impl Lemieux.Extension
  def init(opts) do
    {Capture, capture_opts} = Keyword.fetch!(opts, :capture)

    with {:ok, capture} <- Capture.init(capture_opts) do
      {:ok,
       %{
         home: Keyword.fetch!(opts, :home),
         capture_root: capture.dir,
         capture_hooks: Capture.apply(%Harness{}, capture).hooks,
         enabled: Keyword.get(opts, :enabled, true),
         replay_enabled?: Keyword.get(opts, :replay_enabled?, true),
         permission_spec: opts[:permission_spec],
         replay_policy?: Keyword.get(opts, :replay_policy?, false)
       }}
    end
  end

  @impl Lemieux.Extension
  def apply(harness, state) do
    source =
      Contribution.new!("learning", __MODULE__, state,
        commands: %{
          "inspect" => :observe,
          "undo" => :cancel,
          "off" => :cancel,
          "forget" => :cancel
        }
      )

    harness
    |> Harness.append_hooks(
      prepare_next_turn: fn request, context ->
        # Several private fsyncs form the exposure/undo transaction. A 500 ms
        # deadline interrupted it under Linux CI load; bound the whole local
        # operation at five seconds and abstain without changing the request.
        case Worker.run(
               fn -> operation(state, context, fn -> prepare(request, context, state) end) end,
               5000
             ) do
          {:ok, {:ok, updated}} -> {:ok, updated}
          _unavailable -> {:ok, request}
        end
      end,
      stop: fn reason, context ->
        Worker.run(
          fn -> operation(state, context, fn -> retain(reason, context, state) end) end,
          5000
        )

        case Worker.run(
               fn -> operation(state, context, fn -> refine(context, state) end) end,
               480_000
             ) do
          {:ok, {:deny, feedback}} -> {:deny, feedback}
          _abstained -> :allow
        end
      end,
      session_end: fn reason, context ->
        Worker.run(
          fn -> operation(state, context, fn -> retain(reason, context, state) end) end,
          5000
        )

        :ok
      end
    )
    |> Map.update!(:contributions, &((&1 || []) ++ [source]))
  end

  @impl Lemieux.Extension
  def describe(state),
    do: %{
      "enabled" => state.enabled,
      "learning_requests" => "within_finite_job_allowance",
      "persistent_activation" => false,
      "qualification" => "unconfirmed",
      "refinement" =>
        if(state.replay_enabled?, do: "bounded_verification_replay", else: "disabled_by_host")
    }

  @doc "Reports the project's learning state and controls."
  @spec inspect(home :: Path.t(), cwd :: Path.t()) :: {:ok, map()} | {:error, term()}
  def inspect(home, cwd) do
    root = root(home, cwd)

    with {:ok, control} <- Journal.control(root),
         {:ok, history} <- Lessons.history(store(root, cwd)) do
      count = history_count(root)

      {:ok,
       %{
         "enabled" => control["enabled"],
         "scope" => Storage.scope(cwd),
         "retained" => Enum.count(history, &(&1["status"] != "pruned")),
         "blocked" => control["blocked"],
         "last" => control["last"],
         "delivery" => control["delivery"],
         "evidence_directory" => root,
         "learning_requests" => Map.get(control["last"] || %{}, "learning_requests", 0),
         "accounting" => get_in(control, ["last", "accounting"]),
         "refinement" => get_in(control, ["last", "reason"]) || "awaiting_experience",
         "persistent_activation" => false,
         "history_records" => count,
         "history_limit" => 1000,
         "history_full" => count >= 1000,
         "retention_help" =>
           "Stop workspace sessions and archive the evidence directory before starting a fresh history. Forget removes captures and guidance; it does not reset audit or spending limits."
       }}
    end
  end

  @doc "Persists the project's choice to enable or pause learning."
  @spec set_enabled(home :: Path.t(), cwd :: Path.t(), enabled :: boolean()) ::
          :ok | {:error, term()}
  def set_enabled(home, cwd, enabled) when is_boolean(enabled),
    do: Journal.update(root(home, cwd), &{:ok, Map.put(&1, "enabled", enabled)})

  @doc "Updates the project controls to undo the last learning change."
  @spec undo(home :: Path.t(), cwd :: Path.t()) :: :ok | {:error, term()}
  def undo(home, cwd) do
    Journal.update(root(home, cwd), &undo_control(&1, root(home, cwd)))
  end

  @doc "Applies the retention policy for forgetting the project's learning state."
  @spec forget(home :: Path.t(), cwd :: Path.t()) :: :ok | {:error, term()}
  def forget(home, cwd), do: Retention.forget(home, cwd, root(home, cwd))

  defp undo_control(control, root) do
    case undo_target(control["last"]) do
      %{"lesson_ids" => [_ | _] = ids} = last ->
        receipt =
          Journal.seal(%{
            "action" => "undo",
            "prior_sha256" => last["sha256"],
            "restored_system_sha256" => last["base_system_sha256"],
            "learning_requests" => 0,
            "lesson_ids" => ids
          })

        # Keep undo available after the observation quota fills. There can be
        # at most one such record for each bounded prior application receipt.
        with :ok <- Journal.write(root, "undo-" <> Contract.digest(last) <> ".json", receipt) do
          {:ok,
           control
           |> Map.delete("delivery")
           |> Map.put("blocked", descendants(control, control["blocked"] ++ ids))
           |> Map.put("last", receipt)}
        end

      _none ->
        {:error, :no_task_local_adaptation}
    end
  end

  defp undo_target(%{"action" => action} = last)
       when action in ~w(task_local_context task_local_refinement),
       do: last

  defp undo_target(%{"action" => action, "base_system_sha256" => base} = last)
       when action in ~w(refinement_intent abstained) and is_binary(base),
       do: last

  defp undo_target(_last), do: nil

  @impl Lemieux.Contribution
  def status(state, context) do
    case inspect(state.home, context.cwd) do
      {:ok, info} ->
        enabled = state.enabled and info["enabled"]

        %{
          state: if(info["history_full"], do: :unavailable, else: :ready),
          badge: if(enabled, do: "learning", else: "learning off"),
          message: status_message(info)
        }

      _unavailable ->
        %{state: :unavailable, message: "Learning storage unavailable; original task retained"}
    end
  end

  defp status_message(%{"history_full" => true} = info),
    do: "Learning history is full (1000 records). #{info["retention_help"]}"

  defp status_message(info) do
    [
      quantity(info["retained"], "scoped observation"),
      action_message(info["last"], info["delivery"]),
      delivery_message(info["delivery"]),
      quantity(info["learning_requests"] || "unknown", "learning request"),
      "unconfirmed"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp action_message(%{"action" => action, "delivery" => _}, %{"outcome" => _})
       when action in ~w(task_local_context abstained),
       do: nil

  defp action_message(%{"action" => "abstained", "learning_requests" => 0}, _),
    do: "refinement skipped"

  defp action_message(%{"action" => "abstained"}, _), do: "refinement inconclusive"
  defp action_message(%{"action" => "task_local_context"}, _), do: "recall prepared"
  defp action_message(%{"action" => "task_local_refinement"}, _), do: "task-local refinement"
  defp action_message(%{"action" => "refinement_intent"}, _), do: "verification pending"
  defp action_message(%{"action" => action}, _), do: action
  defp action_message(_last, _delivery), do: "awaiting experience"

  defp delivery_message(%{
         "outcome" => "delivered",
         "added_bytes" => bytes,
         "guidance_count" => count
       }),
       do: "recall delivered (#{bytes} bytes, #{quantity(count, "supported change")})"

  defp delivery_message(%{"outcome" => outcome})
       when outcome in ~w(abstained withheld unconfirmed),
       do: "recall #{outcome}"

  defp delivery_message(_unknown), do: nil

  defp quantity(1, name), do: "1 #{name}"
  defp quantity(count, name), do: "#{count} #{name}s"

  @impl Lemieux.Contribution
  def command(state, "inspect", _args, context), do: status(state, context)

  def command(state, "undo", "", context),
    do: result(undo(state.home, context.cwd), state, context)

  def command(state, "off", "", context),
    do: result(set_enabled(state.home, context.cwd, false), state, context)

  def command(state, "forget", "", context),
    do: result(forget(state.home, context.cwd), state, context)

  def command(_state, _name, _args, _context),
    do: %{state: :error, message: "Use learning inspect, undo, off or forget without arguments"}

  defp operation(state, context, work) do
    if permitted?(state, context),
      do: Journal.operation(root(state.home, context.cwd), work),
      else: work.()
  end

  defp result(:ok, state, context), do: status(state, context)

  defp result(_error, _state, _context),
    do: %{state: :error, message: "Learning change refused; inspect local evidence"}

  defp prepare(request, context, state) do
    root = root(state.home, context.cwd)

    with true <- permitted?(state, context),
         {:ok, control} <- Journal.control(root),
         true <- control["enabled"],
         :ok <- capacity(root),
         %Entry{} = prompt <- Enum.find(Enum.reverse(request.entries), &user?/1),
         binding = binding(request, context, state.permission_spec),
         :ok <-
           Journal.write(root, binding_file(context), %{
             "binding" => binding,
             "prompt_id" => prompt.id,
             "session_id" => context.session_id
           }),
         {:ok, library} <- Retrieval.freeze(store(root, context.cwd), Storage.scope(context.cwd)),
         library =
           library
           |> Map.update!("lesson_ids", fn ids ->
             registered = Map.keys(Map.get(control, "parents", %{}))
             Enum.filter(ids, &(&1 in registered and &1 not in control["blocked"]))
           end)
           |> Journal.seal(),
         {:ok, selected} <-
           Retrieval.retrieve(
             store(root, context.cwd),
             library,
             %{"task" => String.slice(prompt.payload["text"], 0, 2048)},
             binding,
             %{
               "id" => "lmx-" <> Lemieux.ID.generate(),
               "consumer_role" => "task",
               "consumer_id" => context.session_id,
               "model" => request.model,
               "at" => DateTime.to_iso8601(DateTime.utc_now())
             },
             fn _scope, exposure -> audit(root, Exposure.to_map(exposure)) end,
             prefer_supported: true,
             max_results: 2,
             max_note_bytes: 512
           ),
         :ok <- audit(root, selected.receipt),
         {:ok, notes} <- Observation.project(store(root, context.cwd), selected.notes),
         selected = %{selected | notes: notes},
         receipt = receipt(selected, request, context, prompt),
         :ok <- record(root, receipt),
         :ok <-
           Journal.write(root, binding_file(context), %{
             "binding" => binding,
             "prompt_id" => prompt.id,
             "session_id" => context.session_id,
             "base_system_sha256" => receipt["base_system_sha256"],
             "lesson_ids" => receipt["lesson_ids"]
           }) do
      updated = %{request | system: (request.system || "") <> Delivery.text(notes)}

      config =
        refinement_config(root, context, state, %{
          "binding" => binding,
          "prompt_id" => prompt.id,
          "lesson_ids" => receipt["lesson_ids"]
        })

      case TaskLocal.apply(updated, context, config) do
        {:ok, adapted, evidence} ->
          record(
            root,
            Map.merge(evidence, %{
              "base_system_sha256" => Contract.sha256(request.system || ""),
              "delivery" => receipt["delivery"],
              "phase" => "prepared"
            })
            |> Journal.seal()
          )

          {:ok, adapted}

        :unavailable ->
          {:ok, updated}
      end
    else
      _abstain -> {:ok, request}
    end
  end

  defp receipt(selected, request, context, prompt) do
    Journal.seal(%{
      "action" => if(selected.notes == [], do: "abstained", else: "task_local_context"),
      "reason" =>
        if(selected.notes == [],
          do: "no_relevant_experience",
          else: "scoped_observation_retrieval"
        ),
      "session_id" => context.session_id,
      "prompt_id" => prompt.id,
      "lesson_ids" => Enum.map(selected.notes, & &1["id"]),
      "base_system_sha256" => Contract.sha256(request.system || ""),
      "delivery" => Delivery.prepare(context.request_id, request.system || "", selected.notes),
      "retrieval_sha256" => selected.receipt["sha256"],
      "context_sha256" => Contract.sha256(JSON.encode!(selected.notes)),
      "phase" => "prepared",
      "exposure_sha256" => if(selected.exposure, do: selected.exposure.sha256),
      "qualification" => "unconfirmed",
      "learning_requests" => 0,
      "probe" => "abstained_no_authorized_isolated_probe"
    })
  end

  defp record(root, receipt) do
    Journal.update(root, &record_control(&1, root, receipt))
  end

  defp record_control(control, root, receipt) do
    if control["enabled"] and Enum.all?(receipt["lesson_ids"], &(&1 not in control["blocked"])) do
      control = previous_delivery(control, receipt)
      with :ok <- audit(root, receipt), do: {:ok, Map.put(control, "last", receipt)}
    else
      {:error, :learning_policy_changed}
    end
  end

  # A probe settles separately from the request that triggered it. Its
  # receipt can keep that request's verified outcome, never another turn's.
  defp previous_delivery(
         %{"last" => %{"session_id" => session, "prompt_id" => prompt}} = control,
         %{"session_id" => session, "prompt_id" => prompt} = receipt
       )
       when not is_map_key(receipt, "delivery"),
       do: control

  defp previous_delivery(control, _receipt), do: Map.delete(control, "delivery")

  defp retain(reason, context, state) do
    if permitted?(state, context) do
      root = root(state.home, context.cwd)

      with {:ok, control} <- Journal.control(root),
           true <- control["enabled"],
           :ok <- Hooks.session_end(state.capture_hooks, reason, context),
           {:ok, meta} <- Journal.read(root, binding_file(context)),
           {:ok, records} <- Capture.history(state.capture_root, context.cwd) do
        records
        |> Enum.filter(
          &(&1["session_id"] == context.session_id and &1["prompt_id"] == meta["prompt_id"])
        )
        |> Enum.take(16)
        |> Enum.each(&retain_record(&1, root, context, meta))
      end
    end

    :ok
  end

  defp retain_record(record, root, context, meta) do
    authority = authority(root, context, meta)

    with {:ok, sources} <- source_lessons(store(root, context.cwd), meta["lesson_ids"] || []) do
      with {:ok, ids} <-
             CapturedLesson.retain(
               [record],
               context.cwd,
               record["session_id"] <> ":" <> record["prompt_id"],
               store(root, context.cwd),
               authority,
               actor: "lmx",
               source_lessons: sources,
               applicability: applicability(record["command"])
             ) do
        Journal.update(root, &register(&1, ids, meta))
      end
    end
  end

  # Shell arguments contain incidental words and sometimes private values.
  # "Make release notes" used to match the verb in "make test". Give the
  # observation and its supported repair the same verification cues.
  defp applicability(nil), do: ["tool correction"]

  defp applicability(command) do
    cues = Regex.scan(~r/\b(?:test|tests|check|pytest|mix|npm|cargo)\b/i, command)

    ["verification failure recovery", cues |> List.flatten() |> Enum.uniq() |> Enum.join(" ")]
    |> Enum.reject(&(&1 == ""))
  end

  defp authority(root, context, meta) do
    scope = Storage.scope(context.cwd)

    fn ->
      with {:ok, control} <- Journal.control(root),
           true <- control["enabled"] and source_allowed?(control, meta) do
        now = DateTime.utc_now()

        {:ok, policy} =
          Policy.new(%{
            "id" => "lmx-observations/v1",
            "actor" => "lmx",
            "scope" => scope,
            "capabilities" => ["retain"],
            "trust" => "repository",
            "maximum_bytes" => 2048,
            "ttl_ms" => 60_000,
            "expires_at" => DateTime.to_iso8601(DateTime.add(now, 60)),
            "canary" => %{"percent" => 1, "salt" => "inactive", "minimum_observations" => 1}
          })

        {:ok, %{scope: scope, policy: policy, now: now, lesson_context: meta["binding"]}}
      else
        _disabled -> {:error, :learning_disabled}
      end
    end
  end

  defp refine(context, state) do
    root = root(state.home, context.cwd)

    with true <- permitted?(state, context),
         _delivery <- check_delivery(root, context),
         %{job: job} when not is_nil(job) <- Session.budget(context.session),
         {:ok, meta} <- Journal.read(root, binding_file(context)),
         {:ok, records} <- Capture.history(state.capture_root, context.cwd),
         %{} = capture <-
           Enum.find(
             records,
             &(&1["session_id"] == context.session_id and &1["prompt_id"] == meta["prompt_id"] and
                 &1["kind"] == "verification_failure")
           ) do
      TaskLocal.run(
        context,
        Map.put(refinement_config(root, context, state, meta), :capture, capture)
      )
    else
      _unavailable -> :allow
    end
  end

  # At stop the session can still answer snapshot calls. During session_end
  # it is already terminating. Recheck the receipt under the write lock so a
  # concurrent task, opt-out or undo cannot inherit this request's outcome.
  defp check_delivery(root, context) do
    with {:ok, %{"enabled" => true, "last" => %{"delivery" => prepared} = last}} <-
           Journal.control(root),
         true <- last["session_id"] == context.session_id do
      result = Delivery.verify(prepared, Session.snapshot(context.session).entries)

      Journal.update(root, fn
        %{"enabled" => true, "last" => ^last} = current ->
          {:ok, Map.put(current, "delivery", result)}

        _changed ->
          {:error, :learning_policy_changed}
      end)
    end
  end

  defp refinement_config(root, context, state, meta) do
    authorized? = fn ->
      with true <- permitted?(state, context),
           {:ok, control} <- Journal.control(root),
           true <- control["enabled"] and source_allowed?(control, meta),
           do: true,
           else: (_disabled -> false)
    end

    %{
      root: root,
      source_ids: meta["lesson_ids"] || [],
      scope: Storage.scope(context.cwd),
      binding: meta["binding"],
      session_id: context.session_id,
      prompt_id: meta["prompt_id"],
      replay_enabled?: state.replay_enabled?,
      policy?: state.replay_policy?,
      permission_spec: state.permission_spec,
      authorized?: authorized?,
      allowed_sources?: fn ids ->
        case Journal.control(root) do
          {:ok, control} -> source_allowed?(control, %{"lesson_ids" => ids})
          _unavailable -> false
        end
      end,
      record: fn receipt ->
        receipt =
          Map.merge(
            %{
              "lesson_ids" => meta["lesson_ids"] || [],
              # Declining a probe does not withdraw the recall already
              # delivered to the model. Keep that application undoable.
              "base_system_sha256" => meta["base_system_sha256"],
              "session_id" => context.session_id,
              "prompt_id" => meta["prompt_id"]
            },
            receipt
          )
          |> Journal.seal()

        record(root, receipt)
      end,
      proposer_notes: fn -> proposer_notes(root, context, meta) end,
      retain: fn receipt, command ->
        with {:ok, sources} <- source_lessons(store(root, context.cwd), meta["lesson_ids"] || []),
             {:ok, ids} <-
               RefinementLesson.retain(
                 receipt,
                 context.session_id <> ":" <> meta["prompt_id"],
                 store(root, context.cwd),
                 authority(root, context, meta),
                 applicability: applicability(command),
                 source_lessons: sources
               ),
             :ok <- Journal.update(root, &register(&1, ids, meta)),
             do: {:ok, ids}
      end
    }
  end

  defp proposer_notes(root, context, meta) do
    library_store = store(root, context.cwd)

    with {:ok, library} <- Retrieval.freeze(library_store, Storage.scope(context.cwd)),
         library = library |> Map.put("lesson_ids", meta["lesson_ids"] || []) |> Journal.seal(),
         {:ok, selected} <-
           Retrieval.retrieve(
             library_store,
             library,
             %{"task" => "coding test verification failure recovery"},
             meta["binding"],
             %{
               "id" => "lmx-" <> Lemieux.ID.generate(),
               "consumer_role" => "proposer",
               "consumer_id" => context.session_id,
               "model" => meta["binding"]["model"],
               "at" => DateTime.to_iso8601(DateTime.utc_now())
             },
             fn _scope, exposure -> audit(root, Exposure.to_map(exposure)) end,
             prefer_supported: true,
             max_results: 2,
             max_note_bytes: 512
           ),
         :ok <- audit(root, selected.receipt),
         do: Observation.project(library_store, selected.notes)
  end

  defp source_allowed?(control, meta),
    do:
      Enum.all?(meta["lesson_ids"] || [], fn id ->
        id not in control["blocked"] and Map.has_key?(Map.get(control, "parents", %{}), id)
      end)

  defp register(control, ids, meta) do
    if control["enabled"] and source_allowed?(control, meta) do
      parents =
        Enum.reduce(
          ids,
          Map.get(control, "parents", %{}),
          &Map.put(&2, &1, meta["lesson_ids"] || [])
        )

      if map_size(parents) <= 1000,
        do: {:ok, Map.put(control, "parents", parents)},
        else: {:error, :learning_history_limit}
    else
      {:error, :learning_policy_changed}
    end
  end

  defp descendants(control, ids) do
    current = MapSet.new(ids)

    next =
      Enum.reduce(Map.get(control, "parents", %{}), current, fn {id, parents}, blocked ->
        if Enum.any?(parents, &MapSet.member?(blocked, &1)),
          do: MapSet.put(blocked, id),
          else: blocked
      end)

    if next == current,
      do: next |> MapSet.to_list() |> Enum.sort(),
      else: descendants(control, MapSet.to_list(next))
  end

  defp source_lessons(store, ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, sources} ->
      case Lessons.read(store, id) do
        {:ok, lesson} -> {:cont, {:ok, sources ++ [lesson]}}
        error -> {:halt, error}
      end
    end)
  end

  # The live catalog includes host transformations and MCP tools, before
  # temporary disclosure filters such as first-request glob hiding. Assembly
  # order cannot give this first-party extension the last word over host policy.
  defp binding(request, context, permissions),
    do: %{
      "model" => request.model,
      "tools_sha256" =>
        Contract.digest(%{
          "version" => Lemieux.version(),
          "generation" =>
            Contract.json(
              Keyword.take(
                request.params,
                [
                  :reasoning_effort,
                  :temperature,
                  :top_p,
                  :max_tokens,
                  :seed,
                  :presence_penalty,
                  :frequency_penalty
                ]
              )
            ),
          "tools" =>
            Enum.map(
              Session.catalog(context.session),
              &%{
                "name" => Tool.name(&1),
                "description" => Tool.description(&1),
                "schema" => Tool.schema(&1),
                "digest" => Tool.descriptor(&1).digest
              }
            )
        }),
      "environment_sha256" =>
        ImplicitSandbox.digest(Environment.from_context(context), permissions),
      "repository" => Storage.scope(context.cwd)["id"]
    }

  defp permitted?(state, context) do
    state.enabled and is_nil(context[:aside]) and
      context[:root_session_id] in [nil, context.session_id] and project_enabled?(context)
  end

  defp project_enabled?(context) do
    case Inputs.stream_file(
           Environment.from_context(context),
           context.cwd,
           ".lmx/learning.json"
         ) do
      {:ok, stream} -> stream |> Enum.reduce_while("", &policy_chunk/2) |> policy_enabled?()
      {:error, reason} when reason in [:enoent, :not_found] -> true
      _unavailable -> false
    end
  end

  defp policy_chunk(bytes, acc) do
    if is_binary(bytes) and byte_size(acc) + byte_size(bytes) <= 4096,
      do: {:cont, acc <> bytes},
      else: {:halt, :invalid}
  end

  defp policy_enabled?(bytes) when is_binary(bytes),
    do: match?({:ok, %{"enabled" => true}}, JSON.decode(bytes))

  defp policy_enabled?(_invalid), do: false

  defp audit(root, receipt) do
    with :ok <- capacity(root),
         do:
           Journal.write(
             Path.join(root, "evidence"),
             Contract.digest(receipt) <> ".json",
             receipt
           )
  end

  defp capacity(root) do
    if history_count(root) < 1000,
      do: :ok,
      else: {:error, :learning_history_limit}
  end

  defp history_count(root) do
    case File.ls(Path.join(root, "evidence")) do
      {:ok, names} -> length(names)
      {:error, :enoent} -> 0
      _unavailable -> 1000
    end
  end

  defp binding_file(context), do: "binding-" <> Contract.sha256(context.session_id) <> ".json"
  defp root(home, cwd), do: Path.join([home, "learning", Contract.digest(Storage.scope(cwd))])
  defp store(root, cwd), do: LessonFiles.new(Path.join(root, "lessons"), Storage.scope(cwd))
  defp user?(entry), do: entry.type == :user and not Transcript.stop_hook?(entry)
end
