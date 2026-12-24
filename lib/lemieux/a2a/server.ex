defmodule Lemieux.A2A.Server do
  @moduledoc """
  An explicitly mounted, bounded A2A task runtime. The host supplies the
  provider, store, model and supervisor; nothing is started by the library.
  A provider or store that is not a `{module, state}` pair, or a missing
  model, stops the server at mount with `{:invalid_session_options, key}`
  rather than failing every task later.

  `:server_name` selects registration (default this module, nil for anonymous
  instances). `:name` and `:description` describe the public agent. Task options
  are selected by `Lemieux.A2A.Policy`, never copied wholesale from a session.
  `:read_paths` and `:deny_paths` restrict exported data. Keep the journal and
  transcript store outside the exported checkout.

  Defaults: four concurrent tasks, 128 retained tasks, one hour retention,
  three minutes execution including questions, 64 KB input and 256 KB output.
  Session defaults cap each task at eight provider requests and twelve turns.
  `:max_total_requests` (128 by default) reserves each task's full request allowance
  against a lifetime server ceiling, persisted with `:task_directory`. The
  reservation is deliberately not refunded: unreported provider requests must
  not create spend room. Dollar budgets retain the session's unknown-price
  refusal. Usage is informational and never subscription billing.

  Host-selected read-only tools may start owned background work. A normal
  model stop waits for its completion, then resumes under the same reserved
  request allowance and deadline. Cancellation revokes that continuation.
  This does not grant shell access or broaden `Policy`'s exported data scope.

  HTTP hosts must authenticate before calling Handler and supply an opaque,
  stable `:principal`. Tasks are visible only to their owner. Distribution is
  a trusted runtime domain: cookie peers can execute arbitrary BEAM RPC, so
  neither principal checks nor read-only tools sandbox a cookie holder.

  The first accepted user message binds its messageId to the entire message
  for that principal until its task expires. Identical retries return the
  current task immediately, including a later question or a restart failure.
  The JSON-RPC id and delivery options can change between attempts.

  Mount one server and journal per `:tenant`. The tenant is advertised on all
  interfaces. `:extensions` lists AgentExtension declarations implemented by
  the host. Required extension URIs are checked before admission. Set
  `:streaming` to false to disable streaming. An `:extended_card` callback
  receives the authenticated principal and public card and returns
  `{:ok, card}` or `:error`. Only configure `:push_target` for allowlisted
  delivery as described in `Lemieux.A2A.Push`. These callbacks run during
  admission and must be fast, local policy decisions.

  The optional `:prepare_message` callback described in `Lemieux.A2A.Content`
  supports direct replies, explicit rejections, out-of-band authorization
  and formatted artifacts. Authorization consumes the task's normal capacity,
  request reservation and deadline. Cancellation and restart revoke the
  pending prompt. No grant or private prompt is serialized to the journal.
  Direct replies share the same retention and retry limits as tasks.

  A journal restores terminal results and ownership. Executions lost across a
  restart become failed, never silently replayed. Durable workflow resumption,
  tenant quotas across instances and orchestration belong to an orchestrating
  host, not this task projection.
  """
  use GenServer

  defmodule State do
    @moduledoc false
    @derive {Inspect, only: [:admitted]}
    defstruct [:opts, :session_opts, tasks: %{}, replies: %{}, admitted: 0]

    @type t :: %__MODULE__{
            opts: keyword(),
            session_opts: keyword(),
            tasks: map(),
            replies: map(),
            admitted: non_neg_integer()
          }
  end

  alias Lemieux.A2A.{
    Card,
    Content,
    Journal,
    JSONRPC,
    Message,
    Page,
    Policy,
    ProtoJSON,
    Push,
    Request,
    Skill
  }

  alias Lemieux.A2A.Task, as: A2ATask
  alias Lemieux.Background.Completion
  alias Lemieux.Checkpoint.Git
  alias Lemieux.{Session, Usage}
  alias Lemieux.Tools.AskUser.Questionnaire

  @push_ops ~w(create_task_push_notification_config get_task_push_notification_config
                list_task_push_notification_configs delete_task_push_notification_config)a

  @doc """
  Starts a server with the options the module documentation lists.
  `:server_name` registers it: this module by default, `nil` for none.
  """
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    registration =
      case Keyword.get(opts, :server_name, __MODULE__) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, opts, registration)
  end

  @doc "The agent card this server publishes. Options as for `request/3`."
  @spec card(opts :: keyword()) :: {:ok, Card.t()} | {:error, String.t()}
  def card(opts \\ []), do: public(request(:card, %{}, opts))

  @doc """
  Sends a user message, a string or a partial message `Lemieux.A2A.Message.new/1`
  completes, and returns the task it started or continued or a direct reply.
  Set `:tenant` for a tenant-specific server. Send options include
  `:history_length`, `:metadata`, `:accepted_output_modes`, `:push_config` and
  `:return_immediately`. Other options are described under `request/3`.
  """
  @spec ask(message :: String.t() | map(), opts :: keyword()) ::
          {:ok, A2ATask.t() | map()} | {:error, String.t()}
  def ask(message, opts \\ []) do
    local(:send_message, Request.send_message(message, opts), opts)
  end

  @doc "Task `id`, when the caller's principal owns it. Options as for `request/3`."
  @spec get_task(id :: String.t(), opts :: keyword()) :: {:ok, A2ATask.t()} | {:error, String.t()}
  def get_task(id, opts \\ []), do: local(:get_task, Request.get_task(id, opts), opts)

  @doc """
  Cancels task `id` when the caller's principal owns it and it is still running.
  Options as for `request/3`.
  """
  @spec cancel_task(id :: String.t(), opts :: keyword()) ::
          {:ok, A2ATask.t()} | {:error, String.t()}
  def cancel_task(id, opts \\ []), do: local(:cancel_task, Request.cancel_task(id, opts), opts)

  @doc """
  The caller's tasks, filtered and paged by `params` as `ListTasks` takes them.
  Options as for `request/3`.
  """
  @spec list_tasks(params :: map(), opts :: keyword()) :: {:ok, map()} | {:error, String.t()}
  def list_tasks(params \\ %{}, opts \\ []), do: local(:list_tasks, params, opts)

  @doc """
  Sends `watcher` the updates of task `id` as `{:a2a, id, event}` messages, and
  returns the task as it stands. Options as for `request/3`.
  """
  @spec subscribe(id :: String.t(), watcher :: pid(), opts :: keyword()) ::
          {:ok, A2ATask.t()} | {:error, String.t()}
  def subscribe(id, watcher, opts \\ []),
    do: local(:subscribe_to_task, %{"id" => id}, Keyword.put(opts, :stream, watcher))

  # Only local and distribution callers build params from trusted options.
  # The wire adapters must always validate the tenant provided on the wire.
  defp local(operation, params, opts) do
    with {:ok, routed} <- Request.route(params, opts[:tenant]),
         do: public(request(operation, routed, opts))
  end

  @doc """
  Typed host entry point.

  Options: `:server`, the pid or name to call (this module by default);
  `:principal`, the caller's stable identity, which owns the tasks it starts
  (`"distribution"` when not given); and `:timeout`, 190 seconds by default. A
  caller timeout detaches; the task deadline still governs execution.
  """
  @spec request(operation :: atom(), params :: map(), opts :: keyword()) :: tuple()
  def request(operation, params, opts \\ []) do
    case request_with_extensions(operation, params, opts) do
      {:ok, result, _extensions} -> {:ok, result}
      result -> result
    end
  end

  @doc false
  @spec request_with_extensions(operation :: atom(), params :: map(), opts :: keyword()) ::
          tuple()
  def request_with_extensions(operation, params, opts), do: call({operation, params, opts}, opts)

  @doc """
  Delivers a trusted host decision for a task awaiting external authorization.
  Pass the task owner's explicit `:principal` and tenant's `:server`. The host
  authenticates the approval, checks its scope and keeps the actual credential
  outside the task. A grant releases the original prompt once. Denial rejects
  the task. Never expose this local call as a peer operation.
  """
  @spec resolve_authorization(id :: String.t(), decision :: :granted | :denied, opts :: keyword()) ::
          {:ok, A2ATask.t()} | {:error, String.t()}
  def resolve_authorization(id, decision, opts) when decision in [:granted, :denied],
    do: public(call({:authorization, id, decision, opts}, opts))

  defp call(request, opts) do
    GenServer.call(
      Keyword.get(opts, :server, __MODULE__),
      request,
      Keyword.get(opts, :timeout, 190_000)
    )
  catch
    :exit, {:timeout, _} ->
      {:error, "InternalError", "caller timed out; retrieve the task before retrying"}

    :exit, _ ->
      {:error, "InternalError", "this runtime is not answering to other agents"}
  end

  defp public({:error, name, reason}), do: {:error, name <> ": " <> reason}
  defp public(result), do: result

  @impl GenServer
  def init(opts) do
    with :ok <- validate_options(opts),
         :ok <- validate_capabilities(opts),
         session_opts = Policy.session_options(opts),
         :ok <- validate_session_options(session_opts),
         {:ok, data} <- Journal.load(opts[:task_directory]),
         {:ok, tasks, admitted} <- recover(data, opts),
         {:ok, replies} <- recover_replies(Map.get(data, "replies", [])) do
      state = %State{
        opts: opts,
        tasks: tasks,
        replies: replies,
        admitted: admitted,
        session_opts: session_opts
      }

      Process.send_after(self(), :prune, 1_000)
      {:ok, persist(state)}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call({:card, _params, _opts}, _from, state),
    do: {:reply, {:ok, describe(state)}, state}

  def handle_call({:authorization, id, decision, opts}, _from, state) do
    principal = opts[:principal]

    case state.tasks[id] do
      %{owner: owner} when owner != principal -> missing(state)
      %{awaiting: {:authorization, _}} = tracked -> authorization(state, tracked, decision)
      nil -> missing(state)
      _ -> failure(state, "UnsupportedOperation", "task is not awaiting authorization")
    end
  end

  def handle_call({operation, params, opts}, from, state) do
    state = prune(state)

    with :ok <- validate_call(operation, params, opts),
         {:ok, active} <- allowed(operation, params, opts, state.opts) do
      # Return the decision made by the server that admitted this call. A
      # second card lookup could hit a replacement server after a restart.
      case perform(operation, params, Keyword.put(opts, :extensions, active), from, state) do
        {:reply, {:ok, result}, updated} -> {:reply, {:ok, result, active}, updated}
        other -> other
      end
    else
      {:error, reason} -> failure(state, "InvalidParams", reason)
      {:error, name, reason} -> failure(state, name, reason)
    end
  end

  defp validate_call(operation, params, opts) do
    cond do
      not is_list(Keyword.get(opts, :extensions, [])) ->
        {:error, "extensions must be a list"}

      is_binary(principal(opts)) and principal(opts) != "" and byte_size(principal(opts)) <= 512 and
          (is_nil(opts[:stream]) or is_pid(opts[:stream])) ->
        JSONRPC.validate_params(operation, params)

      true ->
        {:error, "invalid caller identity or watcher"}
    end
  end

  defp allowed(:unsubscribe, _, _, _), do: {:ok, []}

  defp allowed(operation, params, opts, server) do
    declarations = Keyword.get(server, :extensions, [])
    requested = Keyword.get(opts, :extensions, [])

    cond do
      params["tenant"] != server[:tenant] ->
        {:error, "InvalidParams", "tenant does not match this interface"}

      not Card.supports?(declarations, requested) ->
        {:error, "ExtensionSupportRequired", "declare all required extensions"}

      (is_pid(opts[:stream]) or operation == :subscribe_to_task) and server[:streaming] == false ->
        {:error, "UnsupportedOperation", "streaming is disabled"}

      operation in @push_ops and is_nil(server[:push_target]) ->
        {:error, "PushNotificationNotSupported", "push notifications are disabled"}

      true ->
        {:ok, Card.active_extensions(declarations, requested)}
    end
  end

  defp perform(:get_extended_agent_card, _params, opts, _from, state) do
    case state.opts[:extended_card] do
      nil ->
        failure(state, "UnsupportedOperation", "no extended card offered")

      resolve ->
        case extended(resolve, principal(opts), describe(state)) do
          {:ok, %Card{} = card} ->
            {:reply, {:ok, card}, state}

          :error ->
            failure(
              state,
              "ExtendedAgentCardNotConfigured",
              "no extended card configured for this caller"
            )

          _ ->
            failure(state, "InvalidAgentResponse", "invalid extended card")
        end
    end
  end

  defp perform(operation, %{"taskId" => id} = params, opts, _from, state)
       when operation in @push_ops do
    with {:ok, tracked} <- owned(state, id, opts),
         {:ok, result, tracked} <- Push.request(operation, params, tracked, state.opts) do
      {:reply, {:ok, result}, put_in(state.tasks[id], tracked)}
    else
      :error -> missing(state)
      {:error, name, reason} -> failure(state, name, reason)
    end
  end

  defp perform(:send_message, %{"message" => message} = params, opts, from, state) do
    config = Map.get(params, "configuration", %{})

    cond do
      message["role"] != "ROLE_USER" ->
        failure(state, "InvalidParams", "send a user message")

      byte_size(JSON.encode!(message)) > limit(state, :max_input_bytes, 64_000) ->
        failure(state, "InvalidParams", "message exceeds input limit")

      Map.has_key?(config, "taskPushNotificationConfig") and is_nil(state.opts[:push_target]) ->
        failure(state, "PushNotificationNotSupported", "use task streaming")

      not Content.accepts?(message, state.opts) ->
        failure(
          state,
          "ContentTypeNotSupported",
          "unsupported content; files and URLs are not fetched"
        )

      not Content.supports?(config["acceptedOutputModes"], state.opts) ->
        failure(state, "ContentTypeNotSupported", "no mutually supported output mode")

      true ->
        prepare_message(
          state,
          message,
          config,
          Keyword.put(opts, :metadata, Map.get(params, "metadata", %{})),
          from
        )
    end
  end

  defp perform(:get_task, params, opts, _from, state) do
    case owned(state, params["id"], opts) do
      {:ok, tracked} -> {:reply, {:ok, history(tracked.task, params)}, state}
      :error -> missing(state)
    end
  end

  defp perform(:cancel_task, params, opts, _from, state) do
    case owned(state, params["id"], opts) do
      {:ok, %{task: task}} when task.state in [:completed, :failed, :canceled, :rejected] ->
        failure(state, "TaskNotCancelable", "the task has ended")

      {:ok, tracked} ->
        state = finish(state, tracked.task.id, :canceled, "Canceled by caller")
        {:reply, {:ok, state.tasks[tracked.task.id].task}, state}

      :error ->
        missing(state)
    end
  end

  defp perform(:subscribe_to_task, params, opts, _from, state) do
    case {owned(state, params["id"], opts), opts[:stream]} do
      {{:ok, %{task: %{state: ending}}}, _watcher}
      when ending in [:completed, :failed, :canceled, :rejected] ->
        failure(state, "UnsupportedOperation", "terminal tasks cannot be subscribed to")

      {{:ok, tracked}, watcher} when is_pid(watcher) and map_size(tracked.watchers) >= 16 ->
        failure(state, "UnsupportedOperation", "task subscriber limit reached")

      {{:ok, tracked}, watcher} when is_pid(watcher) ->
        tracked = watch_add(tracked, watcher)

        unless opts[:snapshot],
          do: send(watcher, {:a2a, tracked.task.id, {:status, tracked.task}})

        {:reply, {:ok, tracked.task}, put_in(state.tasks[tracked.task.id], tracked)}

      {:error, _} ->
        missing(state)

      _ ->
        failure(state, "InvalidParams", "a watcher pid is required")
    end
  end

  defp perform(:unsubscribe, params, opts, _from, state) do
    case owned(state, params["id"], opts) do
      {:ok, tracked} ->
        {removed, kept} =
          Enum.split_with(tracked.watchers, fn {_ref, pid} -> pid == opts[:stream] end)

        Enum.each(removed, fn {ref, _} -> Process.demonitor(ref, [:flush]) end)

        {:reply, {:ok, tracked.task},
         put_in(state.tasks[tracked.task.id], %{tracked | watchers: Map.new(kept)})}

      :error ->
        missing(state)
    end
  end

  defp perform(:list_tasks, params, opts, _from, state) do
    after_time =
      params["statusTimestampAfter"] && Message.nanoseconds(params["statusTimestampAfter"])

    tasks =
      for {_, tracked} <- state.tasks,
          tracked.owner == principal(opts),
          task = tracked.task,
          is_nil(params["contextId"]) or task.context_id == params["contextId"],
          is_nil(params["status"]) or {:ok, task.state} == A2ATask.from_wire(params["status"]),
          is_nil(after_time) or status_time(task) >= after_time,
          do: task

    case Page.fetch(tasks, params, &{status_time(&1), &1.id}) do
      {:ok, page, next} ->
        {:reply,
         {:ok,
          %{
            "tasks" => Enum.map(page, &project(&1, params)),
            "nextPageToken" => next,
            "pageSize" => Map.get(params, "pageSize", 50),
            "totalSize" => length(tasks)
          }}, state}

      {:error, reason} ->
        failure(state, "InvalidParams", reason)
    end
  end

  defp perform(_operation, _params, _opts, _from, state),
    do: failure(state, "UnsupportedOperation", "operation not supported")

  defp extended(resolve, principal, public) do
    case resolve.(principal, public) do
      {:ok, %Card{} = card} ->
        with {:ok, _} <- Card.from_json(Card.to_json(card)), do: {:ok, card}

      other ->
        other
    end
  catch
    _, _ -> :invalid
  end

  defp prepare_message(state, message, config, opts, from) do
    {push, config} = Map.pop(config, "taskPushNotificationConfig")

    case Push.inline(push, message, principal(opts), state.opts) do
      {:ok, notification} ->
        accept_message(
          state,
          message,
          config,
          Keyword.put(opts, :notification, notification),
          from
        )

      {:error, name, reason} ->
        failure(state, name, reason)
    end
  end

  # Admission and continuation are serialized in this server. Keep the
  # fingerprints on the retained task so pruning cannot leave a stale binding.
  # History is a bounded view and may have dropped the first message.
  defp accept_message(state, message, config, opts, from) do
    cond do
      tracked = accepted(state, principal(opts), message["messageId"]) ->
        retry_message(state, tracked, message, config, opts)

      message["taskId"] ->
        continue(state, message, config, opts, from)

      map_size(state.tasks) + map_size(state.replies) >= limit(state, :max_tasks, 128) ->
        failure(state, "UnsupportedOperation", "task retention is at capacity")

      true ->
        prepare_content(state, message, config, opts, from)
    end
  end

  defp accepted(state, owner, id) do
    state.replies[{owner, id}] ||
      Enum.find_value(state.tasks, fn {_id, tracked} ->
        if tracked.owner == owner and Map.has_key?(tracked.accepted, id), do: tracked
      end)
  end

  defp retry_message(state, %{"digest" => digest, "message" => response}, message, _, _) do
    if digest == ProtoJSON.fingerprint(message),
      do: {:reply, {:ok, response}, state},
      else: failure(state, "InvalidParams", "messageId already used for a different message")
  end

  defp retry_message(state, tracked, message, config, opts) do
    watcher = opts[:stream]

    cond do
      tracked.accepted[message["messageId"]] != ProtoJSON.fingerprint(message) ->
        failure(state, "InvalidParams", "messageId already used for a different message")

      not Push.available?(tracked.push, opts[:notification]) ->
        failure(state, "UnsupportedOperation", "task webhook limit reached")

      is_pid(watcher) and map_size(tracked.watchers) >= 16 and
          watcher not in Map.values(tracked.watchers) ->
        failure(state, "UnsupportedOperation", "task subscriber limit reached")

      true ->
        tracked = tracked |> watch_add(watcher) |> Push.attach(opts[:notification], :snapshot)

        {:reply, {:ok, history(tracked.task, config)},
         put_in(state.tasks[tracked.task.id], tracked)}
    end
  end

  defp prepare_content(state, message, config, opts, from) do
    context = %{
      principal: principal(opts),
      tenant: state.opts[:tenant],
      extensions: opts[:extensions],
      metadata: opts[:metadata],
      accepted_output_modes: Map.get(config, "acceptedOutputModes", [])
    }

    case Content.prepare(message, context, state.opts) do
      {:prompt, text, render} ->
        start(
          state,
          message,
          config,
          Keyword.merge(opts, prompt: text, render: render, challenge: nil),
          from
        )

      {:auth_required, reason, text, render} ->
        start(
          state,
          message,
          config,
          Keyword.merge(opts, prompt: text, render: render, challenge: reason),
          from
        )

      {:message, response} ->
        receipt = %{
          "owner" => principal(opts),
          "id" => message["messageId"],
          "digest" => ProtoJSON.fingerprint(message),
          "message" => response,
          "expires" => expiry(state)
        }

        key = {principal(opts), message["messageId"]}
        {:reply, {:ok, response}, persist(put_in(state.replies[key], receipt))}

      {:reject, reason} ->
        reject(state, message, config, opts, reason)

      {:error, name, reason} ->
        failure(state, name, reason)
    end
  end

  defp reject(state, message, config, opts, reason) do
    task = %A2ATask{
      id: Lemieux.ID.generate(),
      context_id: message["contextId"] || Lemieux.ID.generate(),
      history: [Message.project(message)]
    }

    {:ok, task} = A2ATask.transition(task, :rejected, reason)
    accepted = %{message["messageId"] => ProtoJSON.fingerprint(message)}
    tracked = retained(task, principal(opts), accepted, expiry(state))
    tracked = Push.attach(tracked, opts[:notification], :snapshot)
    state = put_in(state.tasks[task.id], tracked) |> persist()
    emit(task)
    {:reply, {:ok, history(task, config)}, state}
  end

  defp start(state, message, config, opts, from) do
    reservation = Keyword.fetch!(state.session_opts, :max_requests)

    cond do
      Enum.count(state.tasks, fn {_id, t} -> t.session != nil end) >=
          limit(state, :max_concurrency, 4) ->
        failure(state, "UnsupportedOperation", "agent is at capacity")

      state.admitted + reservation > limit(state, :max_total_requests, 128) ->
        failure(state, "UnsupportedOperation", "server request allowance exhausted")

      true ->
        start_session(state, message, config, opts, from, reservation)
    end
  end

  defp start_session(state, message, config, opts, from, reservation) do
    case Lemieux.start_session(state.session_opts) do
      {:ok, session} ->
        id = Session.id(session)

        task = %A2ATask{
          id: id,
          context_id: message["contextId"] || Lemieux.ID.generate(),
          state: :working,
          history: [Message.project(message)],
          timestamp: now(),
          metadata: %{
            "lemieux" => %{
              "usage" => Map.new(Usage.empty(), fn {key, _value} -> {key, nil} end),
              "usage_reports" => 0,
              "requests_started" => 0,
              "usage_complete" => false,
              "requests_reserved" => reservation,
              "source" => source(state.session_opts[:cwd])
            }
          }
        }

        monitor = Process.monitor(session)
        runtime = Keyword.get(state.session_opts, :supervisor, Lemieux.Supervisor)
        guard = guard_session(self(), session, runtime, id)

        timer =
          Process.send_after(self(), {:deadline, id}, limit(state, :task_timeout_ms, 180_000))

        tracked = %{
          task: task,
          session: session,
          output: "",
          render: opts[:render],
          accepted_modes: config["acceptedOutputModes"],
          runtime: runtime,
          from: wait_for(config, from, opts[:extensions]),
          owner: principal(opts),
          accepted: %{message["messageId"] => ProtoJSON.fingerprint(message)},
          awaiting: nil,
          question: nil,
          monitor: monitor,
          guard: guard,
          timer: timer,
          watchers: %{},
          push: %{},
          expires: expiry(state)
        }

        tracked = challenge(tracked, opts[:challenge], opts[:prompt])
        tracked = tracked |> watch_add(opts[:stream]) |> Push.attach(opts[:notification])

        state =
          %{
            state
            | admitted: state.admitted + reservation,
              tasks: Map.put(state.tasks, id, tracked)
          }
          |> persist()

        if tracked.awaiting do
          prompted(state, tracked, config, :ok)
        else
          prompted(state, tracked, config, session_call(session, :prompt, [opts[:prompt]]))
        end

      {:error, _reason} ->
        failure(state, "InternalError", "could not create a task session")
    end
  end

  # Allocate the task and start its deadline before asking for approval.
  # No provider request can run until the host releases this private prompt.
  defp challenge(tracked, nil, _), do: tracked

  defp challenge(tracked, reason, prompt) do
    {:ok, task} = A2ATask.transition(tracked.task, :auth_required, reason)
    %{tracked | task: task, from: nil, awaiting: {:authorization, prompt}}
  end

  defp authorization(state, %{task: %{id: id}}, :denied) do
    state = finish(state, id, :rejected, "Authorization declined")
    {:reply, {:ok, state.tasks[id].task}, state}
  end

  defp authorization(state, %{awaiting: {:authorization, prompt}} = tracked, :granted) do
    {:ok, task} = A2ATask.transition(tracked.task, :working)
    tracked = %{tracked | task: task, awaiting: nil}
    state = put_in(state.tasks[task.id], tracked) |> persist()
    prompted(state, tracked, %{}, session_call(tracked.session, :prompt, [prompt]))
  end

  defp prompted(state, tracked, config, :ok) do
    broadcast(tracked, {:status, tracked.task})
    waiting_reply(state, tracked, config)
  end

  defp prompted(state, tracked, config, {:error, _reason}) do
    state = finish(state, tracked.task.id, :failed, "Could not start the task")
    waiting_reply(state, tracked, config)
  end

  defp waiting_reply(state, %{from: nil, task: task}, config),
    do: {:reply, {:ok, history(state.tasks[task.id].task, config)}, state}

  defp waiting_reply(state, _tracked, _config), do: {:noreply, state}

  defp continue(state, message, config, opts, from) do
    case owned(state, message["taskId"], opts) do
      :error ->
        missing(state)

      {:ok, %{awaiting: {:authorization, _}} = tracked} ->
        discuss(state, tracked, message, config, opts)

      {:ok, %{awaiting: nil}} ->
        failure(state, "UnsupportedOperation", "task does not accept a continuation")

      {:ok, tracked} ->
        resume(state, tracked, message, config, opts, from)
    end
  end

  # Clients may negotiate or decline. Even a host callback cannot grant
  # authority on the basis of a wire message. Keep only its retry fingerprint.
  defp discuss(state, tracked, message, config, opts) do
    with true <- room?(tracked, opts) and map_size(tracked.accepted) < 64,
         true <- is_nil(message["contextId"]) or message["contextId"] == tracked.task.context_id,
         {:ok, decision} <- Content.discuss(tracked.task, message, state.opts) do
      tracked =
        put_in(tracked.accepted[message["messageId"]], ProtoJSON.fingerprint(message))

      tracked = tracked |> watch_add(opts[:stream]) |> Push.attach(opts[:notification])
      discussion_reply(state, tracked, decision, config)
    else
      _ -> failure(state, "InvalidParams", "invalid authorization follow-up")
    end
  end

  defp discussion_reply(state, tracked, :deny, config) do
    state = put_in(state.tasks[tracked.task.id], tracked)
    {:reply, {:ok, task}, state} = authorization(state, tracked, :denied)
    {:reply, {:ok, history(task, config)}, state}
  end

  defp discussion_reply(state, tracked, {:wait, text}, config) do
    {:ok, task} = A2ATask.transition(tracked.task, :auth_required, text)
    tracked = %{tracked | task: task}
    state = put_in(state.tasks[task.id], tracked) |> persist()
    broadcast(tracked, {:status, task})
    {:reply, {:ok, history(task, config)}, state}
  end

  defp room?(tracked, opts) do
    Push.available?(tracked.push, opts[:notification]) and
      (is_nil(opts[:stream]) or map_size(tracked.watchers) < 16 or
         opts[:stream] in Map.values(tracked.watchers))
  end

  defp resume(state, tracked, message, config, opts, from) do
    with true <- room?(tracked, opts),
         true <- is_nil(message["contextId"]) or message["contextId"] == tracked.task.context_id,
         {:ok, answer} <- answer(message, tracked.question),
         {:ok, task} <- A2ATask.transition(tracked.task, :working),
         {:ok, tracked} <- accept_answer(state, tracked, message, answer) do
      task = %{task | history: Enum.take(tracked.task.history ++ [Message.project(message)], -64)}

      tracked =
        %{
          tracked
          | task: task,
            awaiting: nil,
            question: nil,
            from: wait_for(config, from, opts[:extensions])
        }
        |> watch_add(opts[:stream])
        |> Push.attach(opts[:notification])

      state = put_in(state.tasks[task.id], tracked) |> persist()
      broadcast(tracked, {:status, task})
      waiting_reply(state, tracked, config)
    else
      _ -> failure(state, "InvalidParams", "invalid or late answer; task was not resumed")
    end
  end

  # Record the binding before unblocking the session. A crash between the
  # answer and the next projection write must still recover a failed task
  # for that message. A synchronous rejection releases the provisional id.
  defp accept_answer(state, tracked, message, answer) do
    pending =
      put_in(tracked.accepted[message["messageId"]], ProtoJSON.fingerprint(message))

    persist(put_in(state.tasks[tracked.task.id], pending))

    case session_call(tracked.session, :answer, [tracked.awaiting, answer]) do
      :ok ->
        {:ok, pending}

      {:error, _} = error ->
        persist(state)
        error
    end
  end

  defp answer(message, %{questionnaire: true, questions: questions}) do
    data = Enum.find_value(message["parts"], &Map.get(&1, "data"))

    questions =
      Enum.map(questions, fn question ->
        Lemieux.Contract.json(question) |> Map.put("id", question.question_id)
      end)

    answers = Questionnaire.normalize_batch({:ok, data}, questions)

    if Enum.all?(answers, &(&1["status"] != "invalid")),
      do: {:ok, data},
      else: {:error, :invalid_answer}
  end

  defp answer(message, _question) do
    if Message.text_only?(message) and Message.text(message) != "",
      do: {:ok, Message.text(message)},
      else: {:error, :invalid_answer}
  end

  defp append_output(%{render: nil} = tracked, chunk) do
    broadcast(tracked, {:delta, chunk})
    %{tracked | task: %{tracked.task | artifacts: [%{"text" => tracked.output}]}}
  end

  defp append_output(tracked, _chunk), do: tracked

  @impl GenServer
  def handle_info({:lemieux, id, {:text_delta, %{text: chunk}}}, state) do
    case state.tasks[id] do
      %{session: session} = tracked when is_pid(session) ->
        text = tracked.output <> chunk

        if byte_size(text) > limit(state, :max_output_bytes, 256_000) do
          {:noreply, finish(state, id, :failed, "Task output limit exceeded")}
        else
          tracked = append_output(%{tracked | output: text}, chunk)
          {:noreply, put_in(state.tasks[id], tracked)}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:lemieux, id, {:question, question}}, state) do
    case state.tasks[id] do
      %{session: session} = tracked when is_pid(session) ->
        {:ok, task} = A2ATask.transition(tracked.task, :input_required, question.question)

        task = %{
          task
          | status_message:
              Message.agent(question.question)
              |> Map.update!("parts", &(&1 ++ [%{"data" => Lemieux.Contract.json(question)}]))
        }

        broadcast(tracked, {:status, task})
        respond(tracked, task)

        tracked = %{
          tracked
          | task: task,
            from: nil,
            awaiting: question.call_id,
            question: question
        }

        {:noreply, put_in(state.tasks[id], tracked) |> persist()}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:lemieux, id, {:entry, %{type: :request}}}, state) do
    case state.tasks[id] do
      %{session: session} = tracked when is_pid(session) ->
        task = tracked.task
        task = update_in(task.metadata["lemieux"]["requests_started"], &(&1 + 1))
        task = put_in(task.metadata["lemieux"]["usage_complete"], false)
        {:noreply, put_in(state.tasks[id], %{tracked | task: task}) |> persist()}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:lemieux, id, {:usage, usage}}, state) do
    case state.tasks[id] do
      %{session: session} = tracked when is_pid(session) ->
        reports = tracked.task.metadata["lemieux"]["usage_reports"]

        previous =
          if reports == 0, do: Usage.empty(), else: tracked.task.metadata["lemieux"]["usage"]

        total = Usage.add(previous, usage)
        task = tracked.task
        task = put_in(task.metadata["lemieux"]["usage"], total)
        task = put_in(task.metadata["lemieux"]["usage_reports"], reports + 1)

        task =
          put_in(
            task.metadata["lemieux"]["usage_complete"],
            reports + 1 == task.metadata["lemieux"]["requests_started"]
          )

        {:noreply, put_in(state.tasks[id], %{tracked | task: task}) |> persist()}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:lemieux, id, {:finished, :stop}}, state) do
    case state.tasks[id] do
      %{session: session} when is_pid(session) ->
        if Completion.settle(session) == :waiting,
          do: {:noreply, state},
          else: {:noreply, finish(state, id, :completed, nil)}

      _finished_or_unknown ->
        {:noreply, state}
    end
  end

  def handle_info({:background_cancelled, id}, state),
    do: {:noreply, finish(state, id, :canceled, "Background command canceled")}

  def handle_info({:lemieux, id, {:finished, reason}}, state),
    do:
      {:noreply,
       finish(
         state,
         id,
         A2ATask.from_finish(reason),
         "Task stopped: #{inspect(reason)}"
       )}

  def handle_info({:deadline, id}, state),
    do: {:noreply, finish(state, id, :failed, "Task execution deadline exceeded")}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    state =
      case Enum.find(state.tasks, fn {_id, tracked} -> tracked.monitor == ref end) do
        {id, _tracked} ->
          finish(state, id, :failed, "Task session exited unexpectedly")

        nil ->
          %{
            state
            | tasks:
                Map.new(state.tasks, fn {id, tracked} ->
                  {id, %{tracked | watchers: Map.delete(tracked.watchers, ref)}}
                end)
          }
      end

    {:noreply, state}
  end

  def handle_info(:prune, state) do
    Process.send_after(self(), :prune, 1_000)
    {:noreply, prune(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state),
    do: Enum.each(state.tasks, fn {_id, tracked} -> cleanup(tracked) end)

  defp finish(state, id, ending, message) do
    case state.tasks[id] do
      %{session: session} = tracked when is_pid(session) ->
        {task, ending, message} = Content.render(tracked, ending, message, state.opts)
        {:ok, task} = A2ATask.transition(task, ending, message)
        task = complete_usage(task)
        cleanup(tracked)

        finished = %{
          tracked
          | task: task,
            session: nil,
            output: "",
            render: nil,
            from: nil,
            awaiting: nil,
            question: nil,
            monitor: nil,
            guard: nil,
            timer: nil,
            watchers: %{},
            expires: expiry(state)
        }

        state = put_in(state.tasks[id], finished) |> persist()

        if tracked.render,
          do: Enum.each(task.artifacts, &broadcast(tracked, {:artifact, &1, false, true}))

        broadcast(tracked, {:status, task})
        respond(tracked, task)
        emit(task)
        state

      _ ->
        state
    end
  end

  defp cleanup(%{session: session} = tracked) when is_pid(session) do
    if tracked.timer, do: Process.cancel_timer(tracked.timer)
    if tracked.monitor, do: Process.demonitor(tracked.monitor, [:flush])
    Enum.each(tracked.watchers, fn {ref, _} -> Process.demonitor(ref, [:flush]) end)
    stop_session(session, tracked.runtime, tracked.task.id)
    if tracked.guard, do: send(tracked.guard, :release)
  end

  defp cleanup(_tracked), do: :ok

  defp stop_session(session, runtime, id) do
    if Process.alive?(session) do
      Completion.cancel(runtime, id)
      Session.cancel(session)
      GenServer.stop(session, :normal)
    end
  catch
    :exit, _ -> :ok
  end

  defp guard_session(server, session, runtime, id) do
    spawn(fn ->
      ref = Process.monitor(server)

      receive do
        :release -> Process.demonitor(ref, [:flush])
        {:DOWN, ^ref, :process, ^server, _reason} -> stop_session(session, runtime, id)
      end
    end)
  end

  defp wait_for(%{"returnImmediately" => true}, _from, _active), do: nil
  defp wait_for(config, from, active), do: {from, config, active}
  defp respond(%{from: nil}, _task), do: :ok

  defp respond(%{from: {from, config, active}}, task),
    do: GenServer.reply(from, {:ok, history(task, config), active})

  defp watch_add(tracked, watcher) when is_pid(watcher) do
    if A2ATask.terminal?(tracked.task) or
         Enum.any?(tracked.watchers, fn {_ref, pid} -> pid == watcher end),
       do: tracked,
       else: %{tracked | watchers: Map.put(tracked.watchers, Process.monitor(watcher), watcher)}
  end

  defp watch_add(tracked, _watcher), do: tracked

  defp broadcast(tracked, event) do
    if match?({:status, _}, event), do: Push.notify(tracked.push, elem(event, 1))
    Enum.each(tracked.watchers, fn {_ref, pid} -> send(pid, {:a2a, tracked.task.id, event}) end)
  end

  defp owned(state, id, opts) do
    case state.tasks[id] do
      %{owner: owner} = tracked -> if owner == principal(opts), do: {:ok, tracked}, else: :error
      nil -> :error
    end
  end

  defp principal(opts), do: Keyword.get(opts, :principal, "distribution")
  defp history(task, %{"historyLength" => 0}), do: %{task | history: []}

  defp history(task, %{"historyLength" => length}),
    do: %{task | history: Enum.take(task.history, -length)}

  defp history(task, _params), do: task

  defp session_call(session, function, arguments) do
    apply(Session, function, [session | arguments])
  catch
    :exit, _ -> {:error, :session_unavailable}
  end

  defp status_time(%{timestamp: nil}), do: -1
  defp status_time(task), do: Message.nanoseconds(task.timestamp)

  defp project(task, params) do
    json = history(task, params) |> A2ATask.to_json()
    if params["includeArtifacts"] == true, do: json, else: Map.delete(json, "artifacts")
  end

  defp missing(state), do: failure(state, "TaskNotFound", "no task here for this caller")
  defp failure(state, name, reason), do: {:reply, {:error, name, reason}, state}
  defp limit(state, key, default), do: Keyword.get(state.opts, key, default)
  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp expiry(state),
    do: System.system_time(:millisecond) + limit(state, :retention_ms, 3_600_000)

  defp prune(state) do
    tasks =
      Map.reject(state.tasks, fn {_id, tracked} ->
        tracked.session == nil and tracked.expires <= System.system_time(:millisecond)
      end)

    replies =
      Map.reject(state.replies, fn {_key, receipt} ->
        receipt["expires"] <= System.system_time(:millisecond)
      end)

    if tasks == state.tasks and replies == state.replies,
      do: state,
      else: persist(%{state | tasks: tasks, replies: replies})
  end

  defp persist(state) do
    data = %{
      "admitted" => state.admitted,
      "replies" => Map.values(state.replies),
      "tenant" => state.opts[:tenant],
      "tasks" =>
        Enum.map(state.tasks, fn {_id, tracked} ->
          %{
            "task" => A2ATask.to_json(tracked.task),
            "owner" => tracked.owner,
            "accepted" => tracked.accepted,
            "expires" => tracked.expires
          }
        end)
    }

    case Journal.save(state.opts[:task_directory], data) do
      :ok -> state
      {:error, reason} -> raise "A2A journal unavailable: #{inspect(reason)}"
    end
  end

  defp recover(%{"tasks" => records, "admitted" => admitted} = data, opts)
       when is_list(records) and is_integer(admitted) and admitted >= 0 do
    if (records == [] and admitted == 0 and data["replies"] in [nil, []]) or
         data["tenant"] == opts[:tenant],
       do: Enum.reduce_while(records, {:ok, %{}, admitted}, &recover_record(&1, &2, opts)),
       else: {:error, :task_journal_tenant_mismatch}
  end

  defp recover(_data, _opts), do: {:error, :invalid_task_journal}

  defp recover_record(record, {:ok, tasks, admitted}, opts) do
    with %{"task" => json, "owner" => owner, "expires" => expires}
         when is_binary(owner) and is_integer(expires) <- record,
         {:ok, task} <- A2ATask.from_json(json),
         accepted =
           Map.get_lazy(record, "accepted", fn ->
             Map.new(task.history, &{&1["messageId"], ProtoJSON.fingerprint(&1)})
           end),
         true <- is_map(accepted) and Enum.all?(accepted, &valid_binding?/1) do
      expires = if A2ATask.terminal?(task), do: expires, else: expiry(%{opts: opts})
      task = recover_task(task)

      tracked = retained(task, owner, accepted, expires)
      {:cont, {:ok, Map.put(tasks, task.id, tracked), admitted}}
    else
      _ -> {:halt, {:error, :invalid_task_journal}}
    end
  end

  defp retained(task, owner, accepted, expires) do
    %{
      task: task,
      owner: owner,
      accepted: accepted,
      expires: expires,
      session: nil,
      output: "",
      render: nil,
      from: nil,
      awaiting: nil,
      question: nil,
      monitor: nil,
      guard: nil,
      timer: nil,
      watchers: %{},
      push: %{}
    }
  end

  defp recover_replies(replies) when is_list(replies) do
    Enum.reduce_while(replies, {:ok, %{}}, fn receipt, {:ok, acc} ->
      with %{
             "owner" => owner,
             "id" => id,
             "expires" => expires,
             "message" => msg,
             "digest" => digest
           }
           when is_binary(owner) and is_integer(expires) <- receipt,
           true <- valid_binding?({id, digest}),
           :ok <- Message.validate(msg) do
        {:cont, {:ok, Map.put(acc, {owner, id}, receipt)}}
      else
        _ -> {:halt, {:error, :invalid_task_journal}}
      end
    end)
  end

  defp recover_replies(_), do: {:error, :invalid_task_journal}

  defp valid_binding?({id, digest}),
    do: is_binary(id) and id != "" and is_binary(digest) and byte_size(digest) == 64

  defp recover_task(task) do
    if A2ATask.terminal?(task),
      do: task,
      else: elem(A2ATask.transition(task, :failed, "Execution lost across server restart"), 1)
  end

  defp validate_capabilities(opts) do
    checks = [
      tenant: &(is_binary(&1) and &1 != ""),
      interfaces: &valid_interfaces?(&1, opts[:tenant]),
      extensions: &Card.extensions?/1,
      streaming: &is_boolean/1,
      extended_card: &is_function(&1, 2),
      push_target: &is_function(&1, 2),
      authorization_message: &is_function(&1, 2),
      prepare_message: &is_function(&1, 2),
      input_modes: &(&1 != [] and Message.strings?(&1)),
      output_modes: &(&1 != [] and Message.strings?(&1))
    ]

    case Enum.find(checks, fn {key, check} ->
           Keyword.has_key?(opts, key) and not check.(opts[key])
         end) do
      nil -> :ok
      {key, _} -> {:error, {:invalid_a2a_option, key}}
    end
  end

  # A server accepts one tenant. Do not advertise another one or let
  # supplemental interface fields override the selected binding or URL.
  defp valid_interfaces?(entries, tenant) do
    is_list(entries) and entries != [] and Enum.all?(entries, &valid_interface?(&1, tenant))
  end

  defp valid_interface?({binding, address}, tenant),
    do: valid_interface?({binding, address, %{}}, tenant)

  defp valid_interface?({binding, address, fields}, tenant) when is_map(fields) do
    address?(binding, address) and
      Map.drop(fields, ["tenant", "protocolVersion"]) == %{} and
      Message.optional?(fields, "tenant", &(is_binary(&1) and &1 == tenant)) and
      Message.optional?(fields, "protocolVersion", &Card.compatible?/1)
  end

  defp valid_interface?(_, _), do: false

  defp address?(:distribution, node) when is_atom(node), do: node not in [nil, false, true]

  defp address?(binding, address),
    do:
      (is_atom(binding) or is_binary(binding)) and binding not in [nil, false, true, ""] and
        is_binary(address) and address != ""

  defp validate_options(opts) do
    limits =
      ~w(max_concurrency max_tasks retention_ms task_timeout_ms max_input_bytes max_output_bytes max_total_requests)a

    if Enum.all?(limits, fn key ->
         not Keyword.has_key?(opts, key) or (is_integer(opts[key]) and opts[key] > 0)
       end) and
         (not Keyword.has_key?(opts, :max_requests) or
            (is_integer(opts[:max_requests]) and opts[:max_requests] > 0)),
       do: :ok,
       else: {:error, :invalid_a2a_limits}
  end

  # Every task session starts from these same options, and
  # `Lemieux.start_session/1` raises in its caller when one is missing or
  # malformed. Here that caller is this server's `handle_call`, so a server
  # mounted without a model crashed on every remote ask, and a peer asking
  # often enough exhausted the host supervisor's restart intensity. Checked
  # once at mount instead, the way `Lemieux.Supervisor.start_link/1` checks
  # its own options, where a host expects a configuration mistake to stop the
  # child. Values are never put in the reason: providers and stores carry
  # credentials in their state.
  defp validate_session_options(session_opts) do
    case Enum.reject([:provider, :store, :model], &session_option?(&1, session_opts[&1])) do
      [] -> :ok
      [key | _rest] -> {:error, {:invalid_session_options, key}}
    end
  end

  defp session_option?(:model, model), do: not is_nil(model)

  defp session_option?(_pair, {module, _state}) when is_atom(module) and not is_nil(module),
    do: true

  defp session_option?(_pair, _value), do: false

  # Both questions go through `Lemieux.Checkpoint.Git`, which asks the
  # repository with nothing it configures run: a task's session can write
  # `.git/config` and the refs, and a plain `git status` here ran the
  # `core.fsmonitor` or filter it put there, on this machine. The revision
  # is the object name alone (`Lemieux.Checkpoint.Git.revision/1`), never
  # the warnings a ref the session wrote makes git print before it.
  defp source(cwd) do
    cwd = cwd || File.cwd!()

    case Git.revision(cwd) do
      {:ok, revision} ->
        %{"kind" => "working_tree", "revision" => revision, "dirty" => dirty(cwd)}

      :none ->
        %{"kind" => "working_tree", "revision" => nil, "dirty" => nil}
    end
  end

  # The first line of `Lemieux.Checkpoint.Git.status/2` is the branch; any
  # other is a change.
  defp dirty(cwd) do
    case Git.status(cwd) do
      {:ok, output} ->
        output
        |> String.split("\n", trim: true)
        |> Enum.any?(&(not String.starts_with?(&1, "## ")))

      {:error, _unknown} ->
        nil
    end
  end

  defp complete_usage(task) do
    if task.metadata["lemieux"]["usage_complete"] do
      task
    else
      put_in(task.metadata["lemieux"]["usage"]["cost_usd"], nil)
    end
  end

  defp emit(task),
    do:
      :telemetry.execute([:lemieux, :a2a, :task, :stop], %{count: 1}, %{
        task_id: task.id,
        state: task.state
      })

  defp interfaces(opts) do
    entries = Keyword.get(opts, :interfaces, [{:distribution, node()}])

    case opts[:tenant] do
      nil ->
        entries

      tenant ->
        Enum.map(entries, fn
          {binding, url} -> {binding, url, %{"tenant" => tenant}}
          {binding, url, fields} -> {binding, url, Map.put(fields, "tenant", tenant)}
        end)
    end
  end

  defp describe(state) do
    Card.for_session(
      %{
        id: to_string(node()),
        model: state.opts[:model],
        cwd: Keyword.get_lazy(state.opts, :cwd, &File.cwd!/0)
      },
      name: state.opts[:name],
      description: state.opts[:description],
      skills:
        Keyword.get_lazy(state.opts, :skills, fn ->
          Skill.from_tools(%{
            cwd: Keyword.get_lazy(state.opts, :cwd, &File.cwd!/0),
            tools: state.session_opts[:tools]
          })
        end),
      interfaces: interfaces(state.opts),
      capabilities: %{
        streaming: Keyword.get(state.opts, :streaming, true),
        push_notifications: not is_nil(state.opts[:push_target]),
        extended_agent_card: not is_nil(state.opts[:extended_card]),
        extensions: Keyword.get(state.opts, :extensions, [])
      },
      input_modes: Keyword.get(state.opts, :input_modes, ["text/plain", "application/json"]),
      output_modes: Keyword.get(state.opts, :output_modes, ["text/plain"]),
      details: Keyword.get(state.opts, :card_details, %{}),
      version: Keyword.get(state.opts, :card_version, "1.0"),
      security_schemes: Keyword.get(state.opts, :security_schemes, %{}),
      security_requirements: Keyword.get(state.opts, :security_requirements, [])
    )
  end
end
