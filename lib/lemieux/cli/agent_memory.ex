defmodule Lemieux.CLI.AgentMemory do
  @moduledoc false

  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Automatic, Encoder, RequestedFact, Search}
  alias Lemieux.Conversation.Command
  alias Lemieux.Embeddings
  alias Lemieux.Environment.{Local, Sandbox}
  alias Lemieux.Extensions.{AgentMemory, Continuity}
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Extensions.Workspace.Containment
  alias Lemieux.Harness
  alias Lemieux.Tools

  @modes %{"off" => :off, "session" => :session, "project" => :project}

  @doc "Resolves the memory mode from the command, flags and personal configuration."
  @spec mode(parsed :: keyword(), config :: Config.t(), command :: atom() | nil) ::
          {:ok, :off | :session | :project} | {:error, String.t()}
  def mode(parsed, config, command) when command in [nil, :tui, :run, :explain] do
    default =
      if command == :tui and not (parsed[:build_ext] || false) and is_nil(parsed[:system]) and
           is_nil(Config.get(config, "system")), do: "session", else: "off"

    name = Keyword.get(parsed, :agent_memory, Config.get(config, "agent_memory", default))
    keys = keys(parsed)

    with {:ok, mode} <- Map.fetch(@modes, name),
         :ok <- check_options(parsed),
         :ok <- Encoder.flags(parsed),
         :ok <- check_search(parsed, mode),
         :ok <- check_keys(mode, keys) do
      {:ok, mode}
    else
      :error -> {:error, "--agent-memory expects off, session or project"}
      error -> error
    end
  end

  def mode(_parsed, _config, _command), do: {:ok, :off}

  # A personal default must never grant a portable definition any inputs.
  @doc "Builds the memory settings for an agent definition."
  @spec definition(options :: struct()) :: {:ok, map()} | {:error, String.t()}
  def definition(options) do
    given = options.given
    required = Keyword.get_values(given, :require_recall_key)

    cond do
      Keyword.take(given, Options.memory_flags() -- [:memory_search]) == [] ->
        {:ok, %{"mode" => "off"}}

      given[:memory_auto] || given[:memory_embedder] ->
        {:error, "--agent accepts required memory keys only"}

      given[:agent_memory] != "project" or given[:memory_access] != "read-only" or required == [] ->
        {:error,
         "--agent needs explicit --agent-memory project, --memory-access read-only and --require-recall-key KEY for memory"}

      "agent_memory" in Config.get(options.config, "disabled_extensions", []) ->
        {:error, "--agent-memory is disabled"}

      true ->
        {:ok,
         %{"mode" => "project", "access" => "read-only", "required" => required, "tool" => false}}
    end
  end

  @doc "Selects the continuity extension for a definition-backed session."
  @spec definition_spec(options :: struct(), context :: map()) ::
          {:ok, Lemieux.Extension.spec() | nil} | {:error, String.t()}
  def definition_spec(options, context) do
    case definition(options) do
      {:ok, %{"mode" => "off"}} ->
        {:ok, nil}

      {:ok, _} ->
        with {:ok, {AgentMemory, opts}} <- project(options.host.state_dir, context, options.given) do
          {:ok, {AgentMemory, Keyword.merge(opts, commands: [], context_only: true)}}
        end

      error ->
        error
    end
  end

  defp keys(parsed),
    do: Keyword.get_values(parsed, :recall_key) ++ Keyword.get_values(parsed, :require_recall_key)

  defp check_options(parsed) do
    cond do
      parsed[:recall_key] && parsed[:require_recall_key] ->
        {:error, "choose either --recall-key or --require-recall-key"}

      Keyword.get(parsed, :memory_access, "read-write") not in ~w(read-only read-write) ->
        {:error, "--memory-access expects read-only or read-write"}

      Keyword.get(parsed, :memory_max_bytes, 2048) not in 1..65_536 ->
        {:error, "--memory-max-bytes expects 1 to 65536"}

      Keyword.get(parsed, :memory_timeout_ms, 150) not in 1..10_000 ->
        {:error, "--memory-timeout-ms expects 1 to 10000"}

      true ->
        :ok
    end
  end

  defp check_search(parsed, mode) do
    cond do
      parsed[:memory_auto] && mode != :project ->
        {:error, "--memory-auto requires project agent memory"}

      parsed[:memory_embedder] &&
          (mode == :off or not Embeddings.valid_local_model?(parsed[:memory_embedder])) ->
        {:error, "--memory-embedder needs enabled memory and a local embedding model name"}

      true ->
        :ok
    end
  end

  defp check_keys(_mode, []), do: :ok

  defp check_keys(:project, keys) do
    if length(keys) <= 8 and Enum.uniq(keys) == keys and
         Enum.all?(keys, &AgentMemory.valid_key?/1),
       do: :ok,
       else:
         {:error,
          "--recall-key expects up to eight distinct memory keys (1–64 lowercase letters, digits, dots, hyphens or underscores, starting with a letter or digit)"}
  end

  defp check_keys(_mode, _keys), do: {:error, "--recall-key requires project agent memory"}

  @doc "Chooses memory access for this session, including resume and profile constraints."
  @spec spec(options :: struct(), opts :: keyword(), context :: map(), profile? :: boolean()) ::
          {:ok, Lemieux.Extension.spec() | nil} | {:error, String.t()}
  def spec(options, opts, context, profile?) do
    with {:ok, {AgentMemory, agent} = spec} <- equipment(options, opts, context, profile?) do
      if managed?(context) or (options.host.interactive_memory and context.new?) do
        managed(options, context, agent, opts)
      else
        {:ok, spec}
      end
    end
  end

  defp managed(options, context, agent, opts) do
    with {:ok, controls} <- controls(options, context) do
      episode = controls && controls[:policy]

      encoder = Encoder.resolve(options.config, options.given, episode, opts)
      episodes = if episode, do: episode_options(episode, agent[:embedder], encoder)
      agent = Keyword.put(agent, :controls, indexed(controls, encoder, opts))

      agent =
        if episode,
          do:
            Keyword.merge(agent,
              mode: :project,
              directory: episode.directory,
              automatic_recall: true,
              timeout_ms: enrolled_timeout(options, agent)
            ),
          else: agent

      # The CLI exposes one budget for the whole handoff, including the
      # nested tool. Leave both defaults intact when the flag was omitted.
      plan = [
        authorize: &session_grant/1,
        focus: :local,
        episodes: episodes,
        timeout_ms: agent[:timeout_ms],
        agent_memory: agent
      ]

      {:ok, {Continuity, Keyword.merge(plan, budget(agent))}}
    end
  end

  defp indexed(controls, nil, _), do: controls

  defp indexed(controls, encoder, opts) do
    lookup = fn grant, text, session ->
      Search.keys(%{encoder | session: session}, grant, text)
    end

    runtime = Keyword.get(opts, :supervisor, Lemieux.Supervisor)
    controls = Map.merge(controls, %{encoder: encoder, indexed_keys: lookup, runtime: runtime})

    if encoder.mode == "auto" do
      Map.merge(controls, %{
        eligible?: &Automatic.eligible?/1,
        session_supported?: &Automatic.session_supported?/2,
        automatic_keys: key_reader(controls),
        automatic_search: &Automatic.select(encoder, &1, &2)
      })
    else
      controls
    end
  end

  # Batch only the stock enrollment grant we issued. A host-supplied
  # replacement may impose further conditions on individual keys.
  defp key_reader(%{policy: policy, decisions: issued}) do
    fn
      ^issued, narrow -> Automatic.keys(policy, narrow)
      _, _ -> {:error, :unauthorized}
    end
  end

  defp episode_options(policy, embedder, encoder) do
    permitted = not is_nil(encoder) or not is_nil(embedder)

    [
      mode: :both,
      embedder: embedder,
      indexed_search: encoder && history_search(encoder),
      search_timeout_ms: encoder && encoder.timeout_ms,
      reader: fn _ -> ProjectMemory.grant(policy, :read, permitted) end
    ]
  end

  defp history_search(encoder) do
    # Keep room inside the tool deadline for a fresh lexical fallback.
    bounded = %{encoder | timeout_ms: max(1, div(3 * encoder.timeout_ms, 4))}

    fn grant, filters, session ->
      Search.history(%{bounded | session: session}, grant, filters)
    end
  end

  defp budget(agent), do: if(agent[:max_bytes], do: [max_bytes: agent[:max_bytes]], else: [])

  # A full private journal is verified separately for projection, selection,
  # fetch and final delivery. Keep an explicit host deadline authoritative.
  defp enrolled_timeout(options, agent) do
    if options.given[:memory_timeout_ms],
      do: agent[:timeout_ms],
      else: max(500, agent[:timeout_ms])
  end

  # Enrollment is a local TUI default for new sessions. It cannot widen an
  # older session, an explicit lifetime, a profile or an unattended invocation.
  defp controls(options, context) do
    state = options.host.state_dir

    if state && controls?(options) && local?(context[:environment]) &&
         Index.disk_supported?() do
      path = directory(state, context.cwd)

      cond do
        Containment.inside?(Containment.real_path(context.cwd), Path.dirname(path)) -> {:ok, nil}
        enroll?(context) -> consent(path)
        true -> {:ok, %{directory: path, enabled: false}}
      end
    else
      {:ok, nil}
    end
  end

  defp controls?(options) do
    options.host.interactive_memory and is_nil(options.given[:agent_memory]) and
      enrollment_allowed?(options.config)
  end

  @doc "Checks whether the existing configuration allows automatic memory enrollment."
  @spec enrollment_allowed?(config :: Config.t()) :: boolean()
  def enrollment_allowed?(config) do
    disabled = Config.get(config, "disabled_extensions", [])

    is_nil(Config.get(config, "agent_memory")) and is_nil(Config.get(config, "system")) and
      "project_memory" not in disabled and "agent_memory" not in disabled
  end

  defp enroll?(context) do
    context.new? or
      (inspect(ProjectMemory.Capture) in recorded_extensions(context) and
         same_project?(context.recorded, workspace(context.cwd)))
  end

  defp consent(path) do
    case ProjectMemory.enrollment(path) do
      {:ok, policy} ->
        {:ok,
         %{
           directory: path,
           enabled: true,
           policy: policy,
           current?: fn -> ProjectMemory.current?(policy) end,
           quote_supported?: &RequestedFact.supported?/2,
           decisions: ProjectMemory.decisions(policy)
         }}

      :off ->
        {:ok, %{directory: path, enabled: false}}

      _ ->
        {:error,
         "Project memory is unreadable. Check its permissions or use --agent-memory session."}
    end
  end

  @doc "Derives project capture from the selected continuity policy and access level."
  @spec capture(spec :: Lemieux.Extension.spec() | nil) :: Lemieux.Extension.spec() | nil
  def capture({Continuity, opts}) do
    agent = opts[:agent_memory]

    if policy = agent[:controls][:policy],
      do: {ProjectMemory.Capture, policy: policy, access: agent[:access]}
  end

  def capture(_), do: nil

  defp session_grant(id), do: {:ok, id, "lmx-session-v1", nil}

  defp managed?(%{new?: true}), do: false
  defp managed?(context), do: inspect(Continuity) in recorded_extensions(context)

  defp recorded_extensions(context),
    do: get_in(context.recorded, ["harness_assembly", "extensions"]) || []

  # Equipment must precede catalog restrictions. Protect the final summarizer
  # even when a later host extension replaced the original strategy. Removing
  # tools on resume must not expose a withdrawn quote in the saved summary.
  @doc "Enforces memory policy on the assembled harness, including resumed sessions."
  @spec protect(harness :: Harness.t(), spec :: Lemieux.Extension.spec() | nil, context :: map()) ::
          Harness.t()
  def protect(harness, {Continuity, opts}, _) do
    {:ok, policy} = Continuity.init(opts)
    Continuity.protect(harness, policy)
  end

  def protect(harness, nil, context) do
    if managed?(context) do
      {:ok, policy} = Continuity.init(authorize: &session_grant/1)
      Continuity.protect(harness, Map.put(policy, :withhold, true))
    else
      harness
    end
  end

  def protect(harness, _, _), do: harness

  defp equipment(options, opts, context, profile?) do
    mode = Map.get(options.host, :agent_memory, :off)

    given =
      if Map.get(options.host, :permission_mode) in ["read_only", "plan"],
        do: Keyword.put(options.given, :memory_access, "read-only"),
        else: options.given

    keys = keys(given)
    disabled = Config.get(options.config, "disabled_extensions", [])

    cond do
      mode == :off ->
        {:ok, nil}

      "agent_memory" in disabled ->
        withheld(keys, "agent_memory is disabled")

      profile? or Keyword.has_key?(opts, :tools) or narrow_catalog?(context) ->
        withheld(keys, "the host supplied a replacement tool catalog")

      mode == :session ->
        session(options, context, given)

      true ->
        project(options.host.state_dir, context, given)
    end
  end

  defp session(options, context, given) do
    if implicit_resume?(options, context),
      do: {:ok, nil},
      else: {:ok, extension(:session, nil, given)}
  end

  # Never widen a pre-memory or deliberately disabled session on upgrade.
  # An explicit grant can still opt in when the stock catalog is intact.
  defp implicit_resume?(options, %{new?: false} = context) do
    is_nil(options.given[:agent_memory]) and is_nil(Config.get(options.config, "agent_memory")) and
      not managed?(context) and inspect(AgentMemory) not in recorded_extensions(context)
  end

  defp implicit_resume?(_, _), do: false

  defp recorded_tools(recorded),
    do: get_in(recorded, ["harness_assembly", "tools"]) || recorded["tools"]

  # Earlier transcripts do not record why a host chose a reduced catalog.
  # Treat a missing stock tool as a deliberate restriction on that session.
  defp narrow_catalog?(%{new?: false, recorded: recorded}) do
    names = recorded_tools(recorded)

    is_list(names) and
      not Enum.all?(Tools.default(), &(Atom.to_string(&1) in names))
  end

  defp narrow_catalog?(_new), do: false

  defp withheld([], _reason), do: {:ok, nil}
  defp withheld(_keys, reason), do: {:error, "--recall-key cannot be applied: " <> reason}

  defp project(nil, _context, _keys),
    do:
      {:error,
       "project agent memory needs a state directory; set LMX_HOME or use --agent-memory session"}

  defp project(state, context, given) do
    root = workspace(context.cwd)
    directory = directory(state, context.cwd)

    cond do
      not Index.disk_supported?() ->
        {:error,
         "project memory requires macOS, Linux, or WSL2; on native Windows use --agent-memory session"}

      not local?(Map.get(context, :environment)) ->
        {:error, "project agent memory requires a local workspace"}

      Containment.inside?(Containment.real_path(context.cwd), Path.dirname(directory)) ->
        {:error, "the working directory must be outside the private agent-memory directory"}

      not context.new? and not same_project?(context.recorded, root) ->
        {:error,
         "this session was recorded outside the current project; resume in its workspace or use --agent-memory session"}

      true ->
        {:ok, extension(:project, directory, given)}
    end
  end

  @doc "Private index for the nearest repository, or the canonical working directory outside Git."
  @spec directory(state_dir :: Path.t(), cwd :: Path.t()) :: Path.t()
  def directory(state_dir, cwd) do
    Path.join([
      Containment.real_path(state_dir),
      "agent-memory",
      Lemieux.Contract.sha256(workspace(cwd))
    ])
  end

  @doc false
  @spec storage_directory(extension :: Lemieux.Extension.spec() | nil) :: Path.t() | nil
  def storage_directory({Continuity, opts}) do
    agent = opts[:agent_memory]
    agent[:directory] || agent[:controls][:policy][:directory]
  end

  def storage_directory({AgentMemory, opts}), do: opts[:directory]
  def storage_directory(nil), do: nil

  @doc false
  @spec check_workspace(options :: keyword(), path :: Path.t() | nil) ::
          :ok | {:error, String.t()}
  def check_workspace(_, nil), do: :ok

  def check_workspace(options, path) do
    cwd = Keyword.get_lazy(options, :cwd, &File.cwd!/0)

    if Lemieux.Contract.sha256(workspace(cwd)) == Path.basename(path),
      do: :ok,
      else: {:error, "project memory workspace changed after preparation"}
  end

  @doc false
  @spec storage_root(extension :: Lemieux.Extension.spec() | nil) :: Path.t() | nil
  def storage_root(spec) do
    if dir = storage_directory(spec), do: Path.dirname(dir)
  end

  # A shared config directory cannot be masked as a whole. Plan the mask
  # during preparation, so explain and the TUI see the same policy. Create
  # its mount point only when a sandboxed session actually starts.
  @doc false
  @spec hide(environment :: Lemieux.Environment.t(), root :: Path.t() | nil) ::
          Lemieux.Environment.t()
  def hide({Sandbox, sandbox} = env, root) when is_binary(root) do
    if Enum.any?(sandbox.hidden, &Sandbox.within?(root, &1)),
      do: env,
      else: {Sandbox, %{sandbox | hidden: [root | sandbox.hidden]}}
  end

  def hide(env, _root), do: env

  @doc false
  @spec runtime_options(
          options :: keyword(),
          environment :: Lemieux.Environment.t(),
          root :: Path.t() | nil
        ) ::
          {:ok, keyword()} | {:error, String.t()}
  def runtime_options(options, _environment, nil), do: {:ok, options}

  def runtime_options(options, environment, root) do
    env = hide(Keyword.get(options, :environment, environment), root)

    with true <- local?(env),
         :ok <- mount(env, root) do
      {:ok, Keyword.put(options, :environment, env)}
    else
      false -> {:error, "project agent memory requires a local workspace"}
      error -> error
    end
  end

  defp mount({Sandbox, %{hidden: hidden}}, root) do
    if root in hidden and (Containment.real_path(root) != root or File.mkdir_p(root) != :ok),
      do: {:error, "could not hide the project agent-memory directory in the sandbox"},
      else: :ok
  end

  defp mount(_env, _root), do: :ok

  defp same_project?(%{"cwd" => cwd}, root) when is_binary(cwd), do: workspace(cwd) == root
  defp same_project?(_unknown, _root), do: false

  defp workspace(cwd), do: cwd |> Containment.real_path() |> Command.Init.project_root()

  defp local?(nil), do: true
  defp local?(Local), do: true
  defp local?({Local, _state}), do: true
  defp local?({Sandbox, %{inner: inner}}), do: local?(inner)
  defp local?(_foreign), do: false

  defp extension(mode, directory, given),
    do:
      {AgentMemory,
       mode: mode,
       directory: directory,
       recall_keys: keys(given),
       access: if(given[:memory_access] == "read-only", do: :read_only, else: :read_write),
       required: Keyword.has_key?(given, :require_recall_key),
       max_bytes: given[:memory_max_bytes],
       automatic_recall: Keyword.get(given, :memory_auto, false),
       embedder: if(given[:memory_embedder], do: Embeddings.local(given[:memory_embedder])),
       timeout_ms:
         Keyword.get(
           given,
           :memory_timeout_ms,
           if(given[:memory_embedder], do: 10_000, else: 150)
         ),
       commands: [Command.AgentMemory]}
end
