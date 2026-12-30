defmodule Lemieux.CLI.ACP.Sessions do
  @moduledoc false

  alias Lemieux.CLI.ACP.Tool
  alias Lemieux.CLI.ACP.Wire
  alias Lemieux.CLI.Models
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.Watches
  alias Lemieux.Harness
  alias Lemieux.MCP.Config
  alias Lemieux.ModelSpec
  alias Lemieux.Session
  alias Lemieux.Store

  @max_sessions 16

  @doc "Maximum concurrent sessions allowed on a single ACP connection."
  @spec max_sessions() :: pos_integer()
  def max_sessions, do: @max_sessions

  @doc "Looks up an open session by `sessionId` in request params."
  @spec fetch(state :: map(), params :: map()) ::
          {:ok, String.t(), map()} | {:error, {:unknown_session, String.t()} | String.t()}
  def fetch(state, %{"sessionId" => id}) when is_binary(id) do
    case Map.fetch(state.sessions, id) do
      {:ok, session} -> {:ok, id, session}
      :error -> {:error, {:unknown_session, id}}
    end
  end

  def fetch(_state, _params), do: {:error, "sessionId is required"}

  @doc "Stores an updated session entry under `id`."
  @spec put(state :: map(), id :: String.t(), session :: map()) :: map()
  def put(state, id, session),
    do: %{state | sessions: Map.put(state.sessions, id, session)}

  @doc """
  Invokes `fun` with the session's pid, finishing and removing the session on exit
  so one dead session never crashes the ACP server or sibling sessions.
  """
  @spec call(
          state :: map(),
          id :: String.t(),
          fun :: (pid() -> result),
          on_dead :: (map(), String.t() -> map())
        ) :: {:ok, result, map()} | {:dead, map()}
        when result: term()
  def call(state, id, fun, on_dead) when is_map(state) and is_binary(id) do
    case Map.fetch(state.sessions, id) do
      {:ok, %{pid: pid}} ->
        try do
          {:ok, fun.(pid), state}
        catch
          :exit, _reason -> {:dead, on_dead.(state, id)}
        end

      :error ->
        {:dead, state}
    end
  end

  @doc "Releases the connection's watch journal as well as the native transcript."
  @spec close(session :: map()) :: :ok
  def close(%{pid: pid, watch: watch}) do
    # Cancelling a busy turn tells its watcher to revoke pending automatic
    # follow-ups. Releasing first would restore that authority on resume.
    # Cancelling an idle session leaves its watch preferences intact.
    safe_pid_call(pid, &Session.cancel/1)

    # A client may reopen this thread in a second process while the first
    # connection stays up for other threads. An idle durable watcher would
    # still own its journal even after the transcript lock was released.
    if watch do
      with {:ok, manager} <- Watches.resolve(watch) do
        safe_pid_call(manager, &Lemieux.Extensions.Watches.release(&1, pid))
      end
    end

    Runtime.stop_session(pid)
  end

  @doc "Opens a new session or attaches/resumes an existing session, caching its `cwd`."
  @spec open(
          method :: String.t(),
          params :: map(),
          servers :: [map()],
          state :: map(),
          on_dead :: (map(), String.t() -> map())
        ) :: {:ok, map(), String.t()} | {:error, map(), term()}
  def open(method, %{"sessionId" => id, "cwd" => cwd}, servers, state, on_dead)
      when method != "session/new" and is_map_key(state.sessions, id) do
    session = state.sessions[id]

    case call(state, id, &Session.info/1, on_dead) do
      {:ok, %{status: :idle, cwd: ^cwd}, state} when session.servers == servers ->
        {:ok, state, id}

      {:ok, _busy_or_different, state} ->
        {:error, state, "Session is busy or has a different workspace/MCP configuration"}

      {:dead, state} ->
        {:error, state, "Session is no longer running"}
    end
  end

  def open(method, params, servers, state, _on_dead) do
    resume = if method == "session/new", do: nil, else: params["sessionId"]
    options = %{state.options | resume: resume}
    # The client can own unsaved buffers and writes. Native team sessions
    # cannot substitute a worktree for this editor's filesystem bridge.
    host = Keyword.merge(state.host, cwd: params["cwd"], interactive?: true, teams: false)

    with :ok <- resume_workspace(method, resume, params["cwd"], state),
         {:ok, prepared} <- Runtime.prepare(options, host),
         harness = Harness.append_mcp_servers(prepared.harness, servers),
         harness = %{harness | tools: Tool.attach(harness.tools, self(), state.filesystem)},
         {:ok, pid} <- Runtime.start(%{prepared | harness: harness}, subscriber: self()),
         {:ok, info} <- safe_pid_call(pid, &Session.info/1) do
      Process.monitor(pid)

      session = %{
        pid: pid,
        watch:
          if(prepared.options[:watch_host][:enabled],
            do: %{supervisor: prepared.options[:supervisor], session_id: info.id}
          ),
        cwd: info.cwd,
        prompt: nil,
        prompt_error: nil,
        queued: [],
        streamed: MapSet.new(),
        servers: servers,
        config_options: nil,
        diffs: %{}
      }

      {:ok, put(state, info.id, session), info.id}
    else
      {:error, reason} -> {:error, state, reason}
    end
  end

  @doc "Replays stored entries for a loaded session through `emit_update`."
  @spec replay(
          state :: map(),
          id :: String.t(),
          emit_update :: (map(), String.t(), map() | nil -> term()),
          on_dead :: (map(), String.t() -> map())
        ) :: {:ok, map()} | {:dead, map()}
  def replay(state, id, emit_update, on_dead) do
    with {:ok, snapshot, state} <- call(state, id, &Session.snapshot/1, on_dead) do
      Enum.each(snapshot.entries, &replay_entry(state, id, &1, emit_update))
      {:ok, state}
    end
  end

  defp replay_entry(state, id, entry, emit_update) do
    Enum.each(entry.payload["tool_calls"] || [], fn call ->
      emit_update.(
        state,
        id,
        Wire.tool(state.version, %{
          id: call["id"],
          name: call["name"],
          arguments: call["arguments"]
        })
      )
    end)

    emit_update.(state, id, Wire.entry(state.version, entry))
  end

  @doc "Emits v2 resume idle state and timestamp updates for a resumed session."
  @spec resume_updates(
          state :: map(),
          id :: String.t(),
          emit_update :: (map(), String.t(), map() | nil -> term()),
          on_dead :: (map(), String.t() -> map())
        ) :: {:ok, map()} | {:dead, map()}
  def resume_updates(state, id, emit_update, on_dead) do
    with {:ok, snapshot, state} <- call(state, id, &Session.snapshot/1, on_dead) do
      entry = List.last(snapshot.entries)
      emit_update.(state, id, %{"sessionUpdate" => "state_update", "state" => "idle"})

      emit_update.(state, id, %{
        "sessionUpdate" => "session_info_update",
        "updatedAt" => DateTime.to_iso8601(entry.at)
      })

      {:ok, state}
    end
  end

  @doc "Applies a single model or reasoning effort setting to `pid`."
  @spec configure(pid :: pid(), values :: map()) :: :ok | {:error, term()}
  def configure(pid, %{"model" => model} = values)
      when map_size(values) == 1 and is_binary(model),
      do: configured(Session.set_model(pid, model))

  def configure(pid, %{"reasoningEffort" => effort} = values)
      when map_size(values) == 1 and is_binary(effort),
      do: configured(Session.set_reasoning_effort(pid, effort))

  def configure(_pid, _values), do: {:error, :invalid_configuration}

  @doc "Parses the optional `atSeq` boundary selector for `_lemieux/fork`."
  @spec fork_selector(params :: map()) ::
          {:ok, {:seq, non_neg_integer()} | nil} | {:error, :invalid_selector}
  def fork_selector(%{"atSeq" => seq}) when is_integer(seq) and seq >= 0, do: {:ok, {:seq, seq}}
  def fork_selector(%{"atSeq" => _invalid}), do: {:error, :invalid_selector}
  def fork_selector(_params), do: {:ok, nil}

  @doc "Validates workspace parameters for session creation and loading."
  @spec validate_workspace(params :: map()) :: :ok | {:error, String.t()}
  def validate_workspace(%{"cwd" => cwd} = params) when is_binary(cwd) do
    if Path.type(cwd) == :absolute and File.dir?(cwd) and
         Map.get(params, "additionalDirectories", []) == [],
       do: :ok,
       else:
         {:error, "cwd must be an existing absolute directory; additional roots are unsupported"}
  end

  def validate_workspace(_params), do: {:error, "cwd is required"}

  @doc "Validates the optional `cwd` filter for `session/list`."
  @spec validate_list_workspace(cwd :: term()) :: :ok | {:error, :invalid_cwd}
  def validate_list_workspace(nil), do: :ok

  def validate_list_workspace(cwd) when is_binary(cwd) do
    if Path.type(cwd) == :absolute, do: :ok, else: {:error, :invalid_cwd}
  end

  def validate_list_workspace(_cwd), do: {:error, :invalid_cwd}

  @doc "Validates the optional `replayFrom` cursor."
  @spec validate_replay_cursor(params :: map()) :: :ok | {:error, String.t()}
  def validate_replay_cursor(%{"replayFrom" => cursor})
      when cursor not in [nil, %{"type" => "start"}],
      do: {:error, "Unsupported replay cursor"}

  def validate_replay_cursor(_params), do: :ok

  @doc "Parses and validates stdio `mcpServers` entries."
  @spec validate_servers(params :: map()) :: {:ok, [map()]} | {:error, String.t()}
  def validate_servers(params) do
    values = Map.get(params, "mcpServers", [])

    if is_list(values) and Enum.all?(values, &stdio_server?/1) and unique_servers?(values),
      do: {:ok, Enum.flat_map(values, &server_config/1)},
      else: {:error, "Only valid stdio MCP servers are supported"}
  end

  @doc "Reparses CLI options when `argv` is present so config edits take effect."
  @spec refresh_options(state :: map()) :: {:ok, map()} | {:error, String.t()}
  def refresh_options(%{argv: nil} = state), do: {:ok, state}

  def refresh_options(state) do
    with {:ok, options} <- Options.parse(state.argv, command: :acp),
         do: {:ok, %{state | options: options}}
  end

  @doc "Checks whether credentials or a host route are configured for opening a session."
  @spec check_credentials(state :: map()) :: :ok | {:error, :authentication_required}
  def check_credentials(state) do
    if Keyword.has_key?(state.host, :provider) or state.options.base_url != nil or
         state.options.ixway != nil or state.options.host.route != nil or
         Models.credential(ModelSpec.provider(state.options.model), state.options.config) !=
           :missing,
       do: :ok,
       else: {:error, :authentication_required}
  end

  @doc "Converts ACP prompt content blocks into plain prompt text."
  @spec prompt_text(blocks :: term()) :: {:ok, String.t()} | {:error, String.t()}
  def prompt_text(blocks) when is_list(blocks) and blocks != [] do
    if Enum.all?(blocks, &text_block?/1),
      do: {:ok, Enum.map_join(blocks, "\n", &block_text/1)},
      else: {:error, "Only text and resource links are supported"}
  end

  def prompt_text(_blocks), do: {:error, "prompt must contain text or resource links"}

  @doc "Parses a pagination cursor for `session/list`."
  @spec cursor(cursor :: term()) :: {:ok, non_neg_integer()} | {:error, :cursor}
  def cursor(nil), do: {:ok, 0}

  def cursor(text) when is_binary(text) do
    case Integer.parse(text) do
      {offset, ""} when offset >= 0 and offset <= 10_000 -> {:ok, offset}
      _invalid -> {:error, :cursor}
    end
  end

  def cursor(_cursor), do: {:error, :cursor}

  @doc "Formats a session index entry as an ACP session descriptor."
  @spec descriptor(item :: map()) :: map()
  def descriptor(item) do
    %{
      "sessionId" => item.id,
      "cwd" => item.cwd,
      "title" => item.preview,
      "updatedAt" => item.updated_at && DateTime.to_iso8601(item.updated_at)
    }
  end

  defp safe_pid_call(pid, fun) do
    {:ok, fun.(pid)}
  catch
    :exit, _reason -> {:error, "Session is no longer running"}
  end

  defp configured({:ok, _value}), do: :ok
  defp configured(error), do: error

  defp unique_servers?(servers) do
    names = Enum.map(servers, & &1["name"])
    length(names) == length(Enum.uniq(names))
  end

  defp stdio_server?(%{"name" => name, "command" => command} = server) do
    is_binary(name) and name != "" and is_binary(command) and command != "" and
      is_list(Map.get(server, "args", [])) and is_list(Map.get(server, "env", [])) and
      Enum.all?(Map.get(server, "args", []), &is_binary/1) and
      Enum.all?(Map.get(server, "env", []), fn
        %{"name" => key, "value" => value} -> is_binary(key) and is_binary(value)
        _invalid -> false
      end)
  end

  defp stdio_server?(_server), do: false

  defp server_config(server) do
    env = Map.new(Map.get(server, "env", []), &{&1["name"], &1["value"]})

    Config.parse(
      %{
        server["name"] => %{
          "command" => server["command"],
          "args" => Map.get(server, "args", []),
          "env" => env
        }
      },
      source: "explicit"
    )
  end

  defp resume_workspace("session/new", _id, _cwd, _state), do: :ok

  defp resume_workspace(_method, id, cwd, state) when is_binary(id) do
    with {:ok, entries} <- Store.read(Runtime.store(state.options, state.host), id),
         entry when not is_nil(entry) <- Enum.find(entries, &(&1.type == :session)),
         true <- entry.payload["cwd"] == cwd do
      :ok
    else
      {:error, _reason} -> {:error, {:unknown_session, id}}
      _invalid -> {:error, "Session is open or belongs to another workspace"}
    end
  end

  defp resume_workspace(_method, _id, _cwd, _state), do: {:error, "sessionId is required"}

  defp text_block?(%{"type" => "text", "text" => text}), do: is_binary(text)

  defp text_block?(%{"type" => "resource_link", "uri" => uri, "name" => name}),
    do: is_binary(uri) and is_binary(name)

  defp text_block?(_block), do: false
  defp block_text(%{"type" => "text", "text" => text}), do: text
  defp block_text(%{"uri" => uri, "name" => name}), do: "Resource #{name}: #{uri}"
end
