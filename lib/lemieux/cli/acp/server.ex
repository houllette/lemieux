defmodule Lemieux.CLI.ACP.Server do
  @moduledoc false
  use GenServer

  alias Lemieux.CLI.ACP.ConfigOptions
  alias Lemieux.CLI.ACP.Questions
  alias Lemieux.CLI.ACP.Sessions
  alias Lemieux.CLI.ACP.Setup
  alias Lemieux.CLI.ACP.Wire
  alias Lemieux.CLI.Config, as: CLIConfig
  alias Lemieux.CLI.Errors
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.SessionIndex
  alias Lemieux.Session
  alias Lemieux.Transcript

  @doc "Starts the ACP server with the host's session and transport options."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  @doc "Queues a line of JSON for the server to decode."
  @spec receive_line(server :: GenServer.server(), line :: binary()) :: :ok
  def receive_line(server, line), do: GenServer.cast(server, {:line, line})
  @doc "Queues an already decoded client message."
  @spec receive_message(server :: GenServer.server(), message :: term()) :: :ok
  def receive_message(server, message), do: GenServer.cast(server, {:message, message})

  @doc "Sends a session-scoped request to the client and waits for its reply."
  @spec client_request(
          server :: pid(),
          session_id :: String.t(),
          method :: String.t(),
          params :: map()
        ) ::
          {:ok, map()} | {:error, atom()}
  def client_request(server, session_id, method, params),
    do: GenServer.call(server, {:client_request, session_id, method, params}, :infinity)

  @doc "Forwards a tool's progress to the client that owns the session."
  @spec tool_event(
          server :: pid(),
          session_id :: String.t(),
          call_id :: String.t(),
          event :: tuple()
        ) :: :ok
  def tool_event(server, session_id, call_id, event),
    do: GenServer.call(server, {:tool_event, session_id, call_id, event}, :infinity)

  @impl true
  def init(opts) do
    {:ok,
     %{
       options: Keyword.fetch!(opts, :options),
       argv: Keyword.get(opts, :argv),
       host: Keyword.fetch!(opts, :host),
       emit: Keyword.fetch!(opts, :emit),
       version: nil,
       used?: false,
       questions?: false,
       filesystem: %{},
       elicitation?: false,
       auth_methods: [],
       sessions: %{},
       pending: %{},
       serial: 0
     }}
  end

  @impl true
  def handle_cast({:line, line}, state) do
    case JSON.decode(line) do
      {:ok, message} -> {:noreply, dispatch(message, state)}
      {:error, _reason} -> {:noreply, failure(state, nil, -32_700, "Invalid JSON")}
    end
  end

  def handle_cast({:message, message}, state), do: {:noreply, dispatch(message, state)}

  @impl true
  def handle_call({:client_request, session_id, method, params}, from, state) do
    if Map.has_key?(state.sessions, session_id) do
      request_id = "lmx-#{state.serial + 1}"
      monitor = Process.monitor(elem(from, 0))
      timer = Process.send_after(self(), {:client_timeout, request_id}, 30_000)
      params = Map.put(params, "sessionId", session_id)

      state.emit.(%{
        "jsonrpc" => "2.0",
        "id" => request_id,
        "method" => method,
        "params" => params
      })

      pending = %{
        kind: :filesystem,
        session_id: session_id,
        from: from,
        monitor: monitor,
        timer: timer
      }

      {:noreply,
       %{state | serial: state.serial + 1, pending: Map.put(state.pending, request_id, pending)}}
    else
      {:reply, {:error, :ecanceled}, state}
    end
  end

  def handle_call({:tool_event, id, call_id, event}, _from, state),
    do: {:reply, :ok, tool_update(state, id, call_id, event)}

  defp dispatch(%{"jsonrpc" => "2.0", "method" => method} = message, state)
       when is_binary(method) do
    params = Map.get(message, "params", %{})

    cond do
      not Map.has_key?(message, "id") ->
        notification(method, params, state)

      not (is_nil(message["id"]) or is_binary(message["id"]) or is_integer(message["id"])) ->
        failure(state, nil, -32_600, "Invalid request id")

      is_map(params) ->
        state =
          if method != "initialize" and state.version != nil,
            do: %{state | used?: true},
            else: state

        request(method, params, message["id"], state)

      true ->
        failure(state, message["id"], -32_602, "Parameters must be an object")
    end
  end

  defp dispatch(%{"jsonrpc" => "2.0", "id" => id} = message, state),
    do: client_reply(id, message, state)

  defp dispatch(_message, state), do: failure(state, nil, -32_600, "Invalid request")

  defp notification("session/cancel", params, %{version: version} = state)
       when not is_nil(version) and is_map(params) do
    case Sessions.fetch(state, params) do
      {:ok, session_id, _session} ->
        case Sessions.call(state, session_id, &Session.cancel/1, &drop_dead/2) do
          {:ok, _result, state} -> state
          {:dead, state} -> state
        end

      _unknown ->
        state
    end
  end

  defp notification(_method, _params, state), do: state

  defp request(
         "initialize",
         %{"protocolVersion" => requested} = params,
         id,
         %{version: nil} = state
       )
       when is_integer(requested) and requested >= 1 and requested <= 65_535 do
    version = if requested == 1, do: 1, else: 2
    supplied = params["capabilities"] || params["clientCapabilities"]
    capabilities = if is_map(supplied), do: supplied, else: %{}
    questions? = match?(%{"_meta" => %{"lemieux" => %{"question" => true}}}, capabilities)

    filesystem = filesystem(version, capabilities)

    state = %{
      state
      | version: version,
        questions?: questions?,
        filesystem: filesystem,
        elicitation?:
          match?(%{"elicitation" => %{"form" => form}} when is_map(form), capabilities)
    }

    methods =
      if CLIConfig.path(state.options.config),
        do: Setup.methods(version, state.argv || [], capabilities, state.host[:acp_launcher]),
        else: []

    state = %{state | auth_methods: methods}
    reply(state, id, Wire.initialize(version, methods))
  end

  defp request("initialize", params, id, %{version: 2, used?: false} = state) do
    initialized = request("initialize", params, id, %{state | version: nil})
    if is_nil(initialized.version), do: %{initialized | version: 2}, else: initialized
  end

  defp request("initialize", %{"protocolVersion" => 0}, id, %{version: nil} = state),
    do:
      failure(state, id, -32_022, "Unsupported protocol version", %{
        "requested" => 0,
        "supported" => [1, 2]
      })

  defp request("initialize", _params, id, %{version: nil} = state),
    do: failure(state, id, -32_602, "protocolVersion must be an integer from 0 to 65535")

  defp request("initialize", _params, id, state),
    do: failure(state, id, -32_600, "Initialization is already complete")

  defp request(_method, _params, id, %{version: nil} = state),
    do: failure(state, id, -32_600, "Initialize first")

  defp request(method, params, id, state)
       when method in ["session/new", "session/load", "session/resume"] do
    with {:ok, state} <- Sessions.refresh_options(state),
         :ok <- Sessions.validate_workspace(params),
         :ok <- Sessions.validate_replay_cursor(params),
         :ok <- Sessions.check_credentials(state),
         true <-
           Map.has_key?(state.sessions, params["sessionId"]) or
             map_size(state.sessions) < Sessions.max_sessions(),
         {:ok, servers} <- Sessions.validate_servers(params),
         {:ok, state, session_id} <- Sessions.open(method, params, servers, state, &drop_dead/2),
         {:ok, state} <- maybe_replay(method, params, state, session_id),
         {:ok, state} <- maybe_resume_updates(method, state, session_id),
         {:ok, options, state} <-
           Sessions.call(state, session_id, &ConfigOptions.list(&1, state.version), &drop_dead/2) do
      session = state.sessions[session_id]
      state = Sessions.put(state, session_id, %{session | config_options: options})

      reply(state, id, %{
        "sessionId" => session_id,
        "configOptions" => options
      })
    else
      false ->
        failure(state, id, -32_603, "Connection session limit reached")

      {:dead, state} ->
        failure(state, id, -32_603, "Session is no longer running")

      {:error, :authentication_required} ->
        if state.auth_methods == [],
          do: failure(state, id, -32_602, "Configure provider credentials with lmx acp setup"),
          else:
            failure(state, id, -32_000, "Configure Lemieux to continue", %{
              "authMethods" => state.auth_methods
            })

      {:error, state, reason} ->
        operation_error(state, id, reason)

      {:error, reason} ->
        operation_error(state, id, reason)
    end
  end

  defp request("session/list", params, id, state) do
    store = Runtime.store(state.options, state.host)

    with :ok <- Sessions.validate_list_workspace(params["cwd"]),
         {:ok, offset} <- Sessions.cursor(params["cursor"]),
         {:ok, items} <- SessionIndex.recent(store, limit: offset + 51, cwd: params["cwd"]) do
      page = items |> Enum.drop(offset) |> Enum.take(50)
      result = %{"sessions" => Enum.map(page, &Sessions.descriptor/1)}

      result =
        if length(items) > offset + 50,
          do: Map.put(result, "nextCursor", to_string(offset + 50)),
          else: result

      reply(state, id, result)
    else
      {:error, _reason} -> failure(state, id, -32_602, "Invalid session list or cursor")
    end
  end

  defp request("session/prompt", params, id, state) do
    with {:ok, session_id, _session} <- Sessions.fetch(state, params),
         {:ok, text} <- Sessions.prompt_text(params["prompt"]),
         {:ok, result, state} <-
           Sessions.call(state, session_id, &Session.prompt(&1, text), &drop_dead/2) do
      session = state.sessions[session_id]

      case result do
        :ok ->
          update(state, session_id, running(state.version))
          Sessions.put(state, session_id, %{session | prompt: id})

        {:error, :busy} when state.version == 2 and length(session.queued) < 16 ->
          Sessions.put(state, session_id, %{
            session
            | queued: [{id, text} | session.queued]
          })

        {:error, reason} ->
          operation_error(state, id, reason)
      end
    else
      {:dead, state} -> failure(state, id, -32_603, "Session is no longer running")
      {:error, reason} -> operation_error(state, id, reason)
    end
  end

  defp request("session/cancel", params, id, state) do
    with {:ok, session_id, _session} <- Sessions.fetch(state, params),
         {:ok, :ok, state} <- Sessions.call(state, session_id, &Session.cancel/1, &drop_dead/2) do
      reply(state, id, %{})
    else
      {:dead, state} -> failure(state, id, -32_603, "Session is no longer running")
      {:ok, {:error, reason}, state} -> operation_error(state, id, reason)
      {:error, reason} -> operation_error(state, id, reason)
    end
  end

  defp request("session/close", params, id, state) do
    case Sessions.fetch(state, params) do
      {:ok, session_id, session} ->
        Sessions.cancel_safe(session.pid)
        Runtime.stop_session(session.pid)
        state = finish(state, session_id, :cancelled)
        state = %{state | sessions: Map.delete(state.sessions, session_id)}
        reply(state, id, %{})

      {:error, {:unknown_session, _id}} ->
        reply(state, id, %{})

      {:error, reason} ->
        operation_error(state, id, reason)
    end
  end

  defp request("_lemieux/steer", params, id, state) do
    with {:ok, session_id, _session} <- Sessions.fetch(state, params),
         text when is_binary(text) <- params["text"],
         {:ok, :ok, state} <-
           Sessions.call(state, session_id, &Session.steer(&1, text), &drop_dead/2) do
      reply(state, id, %{})
    else
      {:dead, state} -> failure(state, id, -32_603, "Session is no longer running")
      {:ok, _error, state} -> failure(state, id, -32_602, "Invalid steering request")
      _error -> failure(state, id, -32_602, "Invalid steering request")
    end
  end

  defp request("_lemieux/fork", params, id, state) do
    with {:ok, session_id, session} <- Sessions.fetch(state, params),
         true <- map_size(state.sessions) < Sessions.max_sessions(),
         {:ok, %{status: :idle, cwd: cwd}, state} <-
           Sessions.call(state, session_id, &Session.info/1, &drop_dead/2),
         {:ok, selector} <- Sessions.fork_selector(params),
         {:ok, forked} <-
           Transcript.fork(Runtime.store(state.options, state.host), session_id, selector),
         {:ok, state, forked} <-
           Sessions.open(
             "session/resume",
             %{"sessionId" => forked, "cwd" => cwd},
             session.servers,
             state,
             &drop_dead/2
           ),
         {:ok, options, state} <-
           Sessions.call(state, forked, &ConfigOptions.list(&1, state.version), &drop_dead/2) do
      forked_session = state.sessions[forked]
      state = Sessions.put(state, forked, %{forked_session | config_options: options})
      reply(state, id, %{"sessionId" => forked})
    else
      false ->
        failure(state, id, -32_603, "Connection session limit reached")

      {:dead, state} ->
        failure(state, id, -32_603, "Session is no longer running")

      {:error, state, _reason} ->
        failure(
          state,
          id,
          -32_602,
          "Fork requires an idle session and a safe transcript boundary"
        )

      _error ->
        failure(
          state,
          id,
          -32_602,
          "Fork requires an idle session and a safe transcript boundary"
        )
    end
  end

  defp request("_lemieux/configure", params, id, state) do
    with {:ok, session_id, _session} <- Sessions.fetch(state, params),
         {:ok, :ok, state} <-
           Sessions.call(
             state,
             session_id,
             &Sessions.configure(&1, Map.delete(params, "sessionId")),
             &drop_dead/2
           ),
         {:ok, info, state} <- Sessions.call(state, session_id, &Session.info/1, &drop_dead/2) do
      reply(state, id, %{"model" => info.model, "reasoningEffort" => info.reasoning_effort})
    else
      {:dead, state} ->
        failure(state, id, -32_603, "Session is no longer running")

      {:ok, _error, state} ->
        failure(
          state,
          id,
          -32_602,
          "Configure accepts one supported model or reasoningEffort setting on an idle session"
        )

      _error ->
        failure(
          state,
          id,
          -32_602,
          "Configure accepts one supported model or reasoningEffort setting on an idle session"
        )
    end
  end

  defp request("session/set_config_option", params, id, state) do
    with {:ok, session_id, _session} <- Sessions.fetch(state, params),
         {:ok, :ok, state} <-
           Sessions.call(
             state,
             session_id,
             &ConfigOptions.set(&1, params, state.version),
             &drop_dead/2
           ) do
      state = config_update(state, session_id)

      case Map.fetch(state.sessions, session_id) do
        {:ok, session} -> reply(state, id, %{"configOptions" => session.config_options})
        :error -> failure(state, id, -32_603, "Session is no longer running")
      end
    else
      {:dead, state} ->
        failure(state, id, -32_603, "Session is no longer running")

      {:error, {:unknown_session, _id} = reason} ->
        operation_error(state, id, reason)

      {:ok, _error, state} ->
        failure(state, id, -32_602, "Unsupported or busy session configuration")

      _error ->
        failure(state, id, -32_602, "Unsupported or busy session configuration")
    end
  end

  defp request(_method, _params, id, state),
    do: failure(state, id, -32_601, "Method not supported")

  defp maybe_replay(method, params, state, session_id) do
    if method == "session/load" or params["replayFrom"] == %{"type" => "start"},
      do: Sessions.replay(state, session_id, &update/3, &drop_dead/2),
      else: {:ok, state}
  end

  defp maybe_resume_updates("session/resume", %{version: 2} = state, session_id),
    do: Sessions.resume_updates(state, session_id, &update/3, &drop_dead/2)

  defp maybe_resume_updates(_method, state, _session_id), do: {:ok, state}

  defp filesystem(1, capabilities) do
    %{
      read: match?(%{"fs" => %{"readTextFile" => true}}, capabilities),
      write: match?(%{"fs" => %{"writeTextFile" => true}}, capabilities)
    }
  end

  defp filesystem(_version, _capabilities), do: %{}

  @impl true
  def handle_info({:lemieux, id, event}, state) do
    if Map.has_key?(state.sessions, id),
      do: {:noreply, event(state, id, event)},
      else: {:noreply, state}
  end

  def handle_info({:acp_tool, id, call_id, event}, state) do
    {:noreply, tool_update(state, id, call_id, event)}
  end

  def handle_info({:client_timeout, request_id}, state) do
    {pending, remaining} = Map.pop(state.pending, request_id)
    if pending, do: release(pending, {:error, :etimedout})
    {:noreply, %{state | pending: remaining}}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    pending =
      Map.reject(state.pending, fn {_id, pending} ->
        if Map.get(pending, :monitor) == ref do
          release(pending, {:error, :ecanceled})
          true
        else
          false
        end
      end)

    state = %{state | pending: pending}

    case Enum.find(state.sessions, fn {_id, session} -> session.pid == pid end) do
      {id, _session} -> {:noreply, drop_dead(state, id)}
      nil -> {:noreply, state}
    end
  end

  defp event(state, id, {:text_delta, chunk}) do
    update(state, id, Wire.chunk("agent_message_chunk", chunk))
    session = state.sessions[id]
    Sessions.put(state, id, %{session | streamed: MapSet.put(session.streamed, chunk.id)})
  end

  defp event(state, id, {:thinking_delta, chunk}) do
    update(state, id, Wire.chunk("agent_thought_chunk", chunk))
    state
  end

  defp event(state, id, {:entry, entry}) do
    state = accepted(state, id, entry)
    session = state.sessions[id]

    duplicate? =
      state.version == 1 and entry.type == :assistant and
        MapSet.member?(session.streamed, entry.id)

    unless duplicate?, do: update(state, id, entry_update(state, id, entry))

    if entry.type == :tool_result,
      do:
        Sessions.put(state, id, %{
          session
          | diffs: Map.delete(session.diffs, entry.payload["call_id"])
        }),
      else: state
  end

  defp event(state, id, {:tool_call, call}) do
    update(state, id, Wire.tool(state.version, call, state.sessions[id].cwd))
    state
  end

  defp event(state, id, {:tool_approval, call}) do
    ask_client(
      state,
      id,
      call.id,
      :approval,
      "session/request_permission",
      Wire.permission(state.version, id, call)
    )
  end

  defp event(%{elicitation?: true} = state, id, {:question, question}) do
    ask_client(
      state,
      id,
      question.call_id,
      {:elicitation, question},
      "elicitation/create",
      Questions.request(id, question)
    )
  end

  defp event(%{questions?: true} = state, id, {:question, question}) do
    ask_client(state, id, question.call_id, :question, "_lemieux/question", %{
      "sessionId" => id,
      "question" => json_shape(question)
    })
  end

  defp event(state, id, {:question, question}) do
    answer = missing_answer(question, "unavailable")

    case Sessions.call(state, id, &Session.answer(&1, question.call_id, answer), &drop_dead/2) do
      {:ok, _result, state} -> state
      {:dead, state} -> state
    end
  end

  defp event(%{version: 1} = state, id, {:error, reason}) do
    case Errors.error_category(reason) do
      :auth -> put_in(state.sessions[id].prompt_error, :authentication)
      _other -> state
    end
  end

  defp event(state, id, {:finished, reason}), do: finish(state, id, reason)

  defp event(state, id, {changed, _previous, _current})
       when changed in [:model_changed, :reasoning_effort_changed] do
    config_update(state, id)
  end

  defp event(state, _id, _event), do: state

  defp entry_update(state, id, %{type: :tool_result} = entry) do
    packet = Wire.entry(state.version, entry)
    diffs = Map.get(state.sessions[id].diffs, entry.payload["call_id"], [])
    Map.update!(packet, "content", &(diffs ++ &1))
  end

  defp entry_update(state, _id, entry), do: Wire.entry(state.version, entry)

  defp tool_update(state, id, call_id, event) do
    case state.sessions do
      %{^id => session} ->
        packet = Wire.tool_event(call_id, event, state.version)
        update(state, id, packet)
        diffs = remember_diff(session.diffs, call_id, event, packet)
        Sessions.put(state, id, %{session | diffs: diffs})

      _closed ->
        state
    end
  end

  defp remember_diff(diffs, call_id, {:diff, _path, _old, _new}, packet),
    do: Map.update(diffs, call_id, packet["content"], &Enum.take(&1 ++ packet["content"], 64))

  defp remember_diff(diffs, _call_id, _event, _packet), do: diffs

  defp config_update(state, id) do
    case Sessions.call(state, id, &ConfigOptions.list(&1, state.version), &drop_dead/2) do
      {:ok, options, state} ->
        session = state.sessions[id]

        if options != session.config_options,
          do:
            update(state, id, %{
              "sessionUpdate" => "config_option_update",
              "configOptions" => options
            })

        Sessions.put(state, id, %{session | config_options: options})

      {:dead, state} ->
        state
    end
  end

  defp accepted(%{version: 2} = state, id, %{type: :user, id: message_id}) do
    case state.sessions[id].prompt do
      nil ->
        state

      request_id ->
        reply(state, request_id, %{"messageId" => message_id})
        Sessions.put(state, id, %{state.sessions[id] | prompt: nil})
    end
  end

  defp accepted(state, _id, _entry), do: state

  defp drop_dead(state, id) do
    if Map.has_key?(state.sessions, id) do
      state = finish(state, id, :error)
      %{state | sessions: Map.delete(state.sessions, id)}
    else
      state
    end
  end

  defp finish(state, id, reason) do
    session = state.sessions[id]

    terminal_reply(state, session, reason)

    if state.version == 2,
      do:
        update(state, id, %{
          "sessionUpdate" => "state_update",
          "state" => "idle",
          "stopReason" => if(reason == :error, do: "error", else: Wire.stop_reason(reason))
        })

    pending =
      Map.reject(state.pending, fn {_key, pending} ->
        if pending.session_id == id do
          release(pending, {:error, :ecanceled})
          true
        else
          false
        end
      end)

    state =
      Sessions.put(%{state | pending: pending}, id, %{
        session
        | prompt: nil,
          prompt_error: nil,
          queued: [],
          streamed: MapSet.new(),
          diffs: %{}
      })

    next_prompt(state, id, Enum.reverse(session.queued), reason)
  end

  defp next_prompt(state, _id, [], _reason), do: state

  defp next_prompt(state, _id, queued, reason) when reason in [:cancelled, :error] do
    Enum.each(queued, fn {request_id, _text} ->
      failure(state, request_id, -32_800, "Prompt cancelled before insertion")
    end)

    state
  end

  defp next_prompt(state, id, [{request_id, text} | rest], _reason) do
    case Sessions.call(state, id, &Session.prompt(&1, text), &drop_dead/2) do
      {:ok, :ok, state} ->
        session = state.sessions[id]
        update(state, id, running(state.version))
        Sessions.put(state, id, %{session | prompt: request_id, queued: Enum.reverse(rest)})

      {:ok, {:error, reason}, state} ->
        state = operation_error(state, request_id, reason)
        next_prompt(state, id, rest, :error)

      {:dead, state} ->
        state = failure(state, request_id, -32_603, "Session is no longer running")
        next_prompt(state, id, rest, :error)
    end
  end

  defp terminal_reply(_state, %{prompt: nil}, _reason), do: :ok

  defp terminal_reply(state, %{prompt: request_id, prompt_error: :authentication}, :error),
    do:
      failure(
        state,
        request_id,
        -32_603,
        "Provider rejected authentication. Update the configured credential and start a new thread."
      )

  defp terminal_reply(state, %{prompt: request_id}, :error),
    do:
      failure(
        state,
        request_id,
        -32_603,
        "Agent request failed; inspect the local transcript or log"
      )

  defp terminal_reply(%{version: 2} = state, %{prompt: request_id}, _reason),
    do: failure(state, request_id, -32_800, "Prompt ended before its user message was committed")

  defp terminal_reply(state, %{prompt: request_id}, reason),
    do: reply(state, request_id, %{"stopReason" => Wire.stop_reason(reason)})

  defp ask_client(state, id, call_id, kind, method, params) do
    request_id = "lmx-#{state.serial + 1}"
    state.emit.(%{"jsonrpc" => "2.0", "id" => request_id, "method" => method, "params" => params})

    if state.version == 2,
      do: update(state, id, %{"sessionUpdate" => "state_update", "state" => "requires_action"})

    pending = %{
      session_id: id,
      call_id: call_id,
      kind: kind,
      questionnaire?: get_in(params, ["question", "questionnaire"]) == true
    }

    %{state | serial: state.serial + 1, pending: Map.put(state.pending, request_id, pending)}
  end

  defp client_reply(id, message, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      {%{kind: :filesystem} = pending, remaining} ->
        result =
          case message do
            %{"result" => result} when is_map(result) -> {:ok, result}
            _invalid -> {:error, :eio}
          end

        release(pending, result)
        %{state | pending: remaining}

      {pending, remaining} ->
        state = %{state | pending: remaining}

        case Sessions.call(
               state,
               pending.session_id,
               &resolve(&1, pending, message["result"]),
               &drop_dead/2
             ) do
          {:ok, _result, state} ->
            update(state, pending.session_id, running(state.version))
            state

          {:dead, state} ->
            state
        end
    end
  end

  defp release(%{kind: :filesystem} = pending, result) do
    Process.cancel_timer(pending.timer)
    Process.demonitor(pending.monitor, [:flush])
    GenServer.reply(pending.from, result)
  end

  defp release(_pending, _result), do: :ok

  defp resolve(pid, %{kind: :approval, call_id: call}, result) do
    decision =
      if match?(%{"outcome" => %{"outcome" => "selected", "optionId" => "allow"}}, result),
        do: :allow,
        else: {:deny, "Client rejected permission"}

    Session.resolve_tool(pid, call, decision)
  end

  defp resolve(pid, %{kind: {:elicitation, question}, call_id: call}, result),
    do: Session.answer(pid, call, Questions.answer(question, result))

  defp resolve(pid, %{kind: :question, call_id: call}, %{"answer" => answer})
       when is_binary(answer) or is_map(answer),
       do: Session.answer(pid, call, answer)

  defp resolve(pid, %{kind: :question, call_id: call} = pending, _result),
    do:
      Session.answer(
        pid,
        call,
        missing_answer(%{questionnaire: pending.questionnaire?}, "cancelled")
      )

  defp missing_answer(%{questionnaire: true}, status), do: %{"status" => status}

  defp missing_answer(_question, "cancelled"),
    do: "Client cancelled the question; no answer was provided."

  defp missing_answer(_question, _status),
    do: "Client does not support questions; no answer was provided."

  defp running(2), do: %{"sessionUpdate" => "state_update", "state" => "running"}
  defp running(_version), do: nil

  defp json_shape(value), do: value |> JSON.encode!() |> JSON.decode!()
  defp safe_reason(reason) when is_binary(reason), do: reason
  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason(_reason), do: "Session operation failed; inspect the local log"
  defp update(_state, _id, nil), do: :ok

  defp update(state, id, update),
    do:
      state.emit.(%{
        "jsonrpc" => "2.0",
        "method" => "session/update",
        "params" => %{"sessionId" => id, "update" => update}
      })

  defp reply(state, nil, _result), do: state

  defp reply(state, id, result) do
    state.emit.(%{"jsonrpc" => "2.0", "id" => id, "result" => result})
    state
  end

  defp operation_error(state, id, {:unknown_session, session_id}),
    do: failure(state, id, -32_002, "Unknown session", %{"sessionId" => session_id})

  defp operation_error(state, id, reason), do: failure(state, id, -32_602, safe_reason(reason))

  defp failure(state, id, code, message, data \\ nil) do
    error = %{"code" => code, "message" => message}
    error = if data, do: Map.put(error, "data", data), else: error

    state.emit.(%{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => error
    })

    state
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.sessions, fn {_id, session} ->
      if Process.alive?(session.pid) do
        Sessions.cancel_safe(session.pid)
        Runtime.stop_session(session.pid)
      end
    end)

    Enum.each(state.pending, fn {_id, pending} -> release(pending, {:error, :ecanceled}) end)
  end
end
