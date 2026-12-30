defmodule Lemieux.CLI.Runtime.Recipe do
  @moduledoc false

  alias Lemieux.CLI.AgentMemory
  alias Lemieux.CLI.Browser.Settings, as: BrowserSettings
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.Runtime.Inputs
  alias Lemieux.CLI.SystemOneCompaction
  alias Lemieux.CLI.SystemOneInference
  alias Lemieux.CLI.Teams
  alias Lemieux.CLI.Watches
  alias Lemieux.Conversation.Command.Builtin
  alias Lemieux.Extensions.ApplyPatch
  alias Lemieux.Extensions.Browser.Actions, as: BrowserActions
  alias Lemieux.Extensions.Capture
  alias Lemieux.Extensions.Checkpoints
  alias Lemieux.Extensions.Hooks, as: HooksExtension
  alias Lemieux.Extensions.MCP, as: MCPExtension
  alias Lemieux.Extensions.MCPDiscovery
  alias Lemieux.Extensions.Permissions
  alias Lemieux.Extensions.Search
  alias Lemieux.Extensions.Web
  alias Lemieux.Extensions.Web.Brave
  alias Lemieux.Extensions.Workspace
  alias Lemieux.Extensions.Workspace.Discovery
  alias Lemieux.Harness
  alias Lemieux.MCP.Config, as: MCPConfig

  # The screen's fields a host may pass beside the session's; the full list
  # of base fields is `base_fields/0`.
  @host_fields [
    :theme,
    :themes,
    :keys,
    :layout,
    :status_line,
    :followups,
    :processing,
    :startup_animation,
    :notices,
    :renderers,
    :commands
  ]
  # Insert lmx equipment after the last selected anchor. Only a new session
  # gets extra tools. A resume must preserve a deliberately reduced catalog
  # (Lemieux.ConfigurationTest).
  @equipment_anchors [
    :hooks,
    :config_hooks,
    :permissions,
    :mcp,
    :profile,
    :interactive,
    :web,
    :elixir
  ]
  # The base is the parsed options and the host's own harness fields. On a
  # resume it also carries the recorded prompt and catalog, so the extensions
  # compose over what the transcript says rather than over the defaults; a
  # value passed back unchanged writes nothing new. `Lemieux.Harness` says why
  # the struct cannot do this for itself.
  @doc "Builds the initial harness from the host fields and any recorded session inputs."
  @spec base(
          options :: Options.t(),
          opts :: keyword(),
          recorded :: map(),
          resume :: String.t() | nil,
          loaded :: list()
        ) :: Harness.t()
  def base(options, opts, recorded, resume, loaded) do
    opts
    |> Keyword.take(base_fields())
    |> Inputs.defaults(options, recorded, resume)
    # A seam rather than configuration: how this host authorizes, not part of
    # what the session is, and a resumed session must not inherit somebody
    # else's credential store from a transcript.
    |> Keyword.put_new_lazy(:mcp_auth, fn -> Runtime.auth(options) end)
    |> Harness.new()
    |> with_loaded(loaded)
  end

  # What was loaded goes in the context before assembly, beside where
  # `Lemieux.Harness.session_options/1` will put `"applied"`: the transcript
  # then says not only which module shaped the session but which build of it,
  # from which directory. An empty list writes nothing, so a session with no
  # extensions of its own has the context it always had.
  defp with_loaded(harness, []), do: harness

  defp with_loaded(harness, loaded) do
    Harness.update_harness_context(harness, fn context ->
      extensions = Map.get(context, "extensions", %{})
      provenance = Enum.map(loaded, &identity(&1.provenance))
      Map.put(context, "extensions", Map.put(extensions, "loaded", provenance))
    end)
  end

  # A personal script is identified by where the user placed it. A
  # package carries its own identity and relocatable content digests.
  defp identity(%{"package" => _} = provenance), do: Map.delete(provenance, "directory")
  defp identity(provenance), do: provenance

  # Host `opts` that are harness fields go on the base as they are: a host
  # passing `max_cost_usd:` or `status_line:` is setting that field. Everything
  # else a host may pass — the seams (`:provider`, `:store`, `:subscriber`,
  # `:cwd`) and this module's own options — is read where it is used. A
  # function rather than an attribute so the list is read at runtime: an
  # attribute would make this module recompile whenever the harness changes.
  defp base_fields, do: Harness.session_fields() ++ @host_fields

  # Runtime.standard_tools/2 uses these tags to select catalog extensions.
  # In coding_extensions/4, each loaded record supplies its spec after
  # learning and before checkpoints. Host extensions can wrap them all.
  @doc "Orders the selected extensions for catalog construction and subsequent composition."
  @spec extensions(options :: Options.t(), opts :: keyword(), context :: map(), loaded :: list()) ::
          {:ok, keyword()} | {:error, term()}
  def extensions(options, opts, context, loaded) do
    if options.given[:agent] do
      # Agent directories supply tools and prompt. The host still owns approval,
      # sandboxing, checkpoints and the final-result contract.
      with {:ok, memory} <- AgentMemory.definition_spec(options, context) do
        recipe = [
          hooks: hooks(options, opts, context),
          config_hooks: config_hooks(options, context),
          permissions: permissions_spec(options, context),
          profile: Keyword.fetch!(opts, :profile),
          definition_memory: memory,
          checkpoints: checkpoints(options, context)
        ]

        {:ok, enabled_extensions(recipe, disabled(options), opts)}
      end
    else
      coding_extensions(options, opts, context, loaded)
    end
  end

  @doc "The interactive host can offer a new lead session without equipping the current agent."
  @spec team_setup(options :: Options.t(), opts :: keyword()) :: map() | nil
  def team_setup(options, opts) do
    restricted? = profile?(options, opts) or options.elixir or not is_nil(options.given[:agent])
    Teams.setup(options, opts, restricted?)
  end

  defp profile?(options, opts),
    do: Keyword.has_key?(opts, :profile) or options.extension_profile != nil or options.build_ext

  defp coding_extensions(options, opts, context, loaded) do
    disabled = disabled(options)
    profile? = profile?(options, opts)

    elixir = elixir(options, context)
    restricted? = profile? or elixir_profile?(elixir)

    with :ok <- Teams.validate_activation(options, opts, context, restricted?),
         {:ok, memory} <-
           AgentMemory.spec(options, opts, context, restricted?),
         {:ok, web} <- web_spec(options, context, disabled, profile?),
         {:ok, systemone} <- SystemOneCompaction.spec(options.config, options.ixway),
         {:ok, inference} <- inference_spec(options, restricted?) do
      recipe = recipe(options, opts, context, web, elixir, profile?)
      capture = capture(options, context, profile?)

      {:ok,
       recipe
       |> with_lmx_equipment(options, context, catalog?(context, elixir, profile?), memory)
       |> insert_after(@equipment_anchors ++ [:search, :planning, :browser, :agent_memory],
         teams: Teams.spec(options, opts, context, restricted?)
       )
       |> Enum.concat(a2ui: if(Keyword.get(opts, :a2ui, false), do: Lemieux.Extensions.A2UI))
       |> Enum.concat(learning: learning(options, opts, context, capture, disabled, loaded))
       |> Enum.concat(Enum.map(loaded, &{:loaded, &1.spec}))
       |> Enum.concat(checkpoints: checkpoints(options, context))
       |> Enum.concat(capture: capture)
       |> Enum.concat(project_memory: AgentMemory.capture(memory))
       |> Enum.concat(workflow: Lemieux.Extensions.Workflow)
       |> Enum.concat(watches: Watches.spec(options, opts, restricted?))
       |> Enum.concat(
         session_summary:
           if(context.interactive? and not profile?, do: Lemieux.CLI.SessionSummary)
       )
       |> enabled_extensions(disabled, opts)
       # Selection can disclose an authored goal and tool metadata. Run
       # host redactions and catalog filters before considering either.
       |> with_discovery(options, disabled)
       |> Enum.concat(if(inference, do: [systemone_inference: inference], else: []))
       |> then(fn extensions ->
         if systemone, do: extensions ++ [{:systemone, systemone}], else: extensions
       end)}
    end
  end

  defp enabled_extensions(recipe, disabled, opts) do
    recipe
    |> Enum.reject(fn {name, spec} ->
      is_nil(spec) or MapSet.member?(disabled, Atom.to_string(name))
    end)
    |> Enum.concat(Enum.map(Keyword.get(opts, :extensions, []), &{:host, &1}))
  end

  defp capture(options, context, profile?) do
    settings = Config.get(options.config, "capture", %{})
    enabled = settings != false and (not is_map(settings) or Map.get(settings, "enabled", true))

    if enabled and not profile? and is_binary(options.host.state_dir) and
         Map.has_key?(context, :store) do
      limits = if is_map(settings), do: Map.delete(settings, "enabled"), else: %{}

      opts = capture_options(limits)
      {Capture, [dir: Path.join(options.host.state_dir, "capture"), store: context.store] ++ opts}
    end
  end

  defp capture_options(limits) do
    keys =
      ~w(max_input_bytes max_file_bytes max_files timeout_ms retention_days max_records verification_commands)a

    Enum.flat_map(keys, fn key ->
      case Map.fetch(limits, Atom.to_string(key)) do
        {:ok, value} -> [{key, value}]
        :error -> []
      end
    end)
  end

  defp learning(options, opts, context, capture, disabled, loaded) do
    settings = Config.get(options.config, "learning", true)

    if not is_nil(capture) and not MapSet.member?(disabled, "capture") and
         not MapSet.member?(disabled, "learning") do
      {Lemieux.CLI.Learning.Loop,
       [
         home: options.host.state_dir,
         capture: capture,
         enabled: settings != false,
         replay_enabled?: Keyword.get(opts, :learning_replay, true) == true,
         permission_spec: permissions_spec(options, context),
         # Arbitrary hooks, executable extensions and remote environments need
         # their own relocation contract. A stock replay must not silently drop
         # a policy that constrained the original task.
         replay_policy?: replay_policy?(options, opts, loaded)
       ]}
    end
  end

  defp replay_policy?(options, opts, loaded) do
    loaded == [] and is_nil(options.hooks_config) and is_nil(options.system) and
      is_nil(opts[:system]) and replay_options?(opts) and
      Config.get(options.config, "hooks", %{}) == %{}
  end

  defp replay_options?(opts) do
    not Enum.any?([:tools, :host_tools, :harness, :messages, :guard], &Keyword.has_key?(opts, &1)) and
      Keyword.get(opts, :extensions, []) == [] and Keyword.get(opts, :hooks, []) == []
  end

  defp web_spec(options, context, disabled, profile?) do
    if MapSet.member?(disabled, "web") or (profile? and Options.automatic_web?(options)),
      do: {:ok, nil},
      else: web(options, context)
  end

  defp inference_spec(_options, true), do: {:ok, nil}
  defp inference_spec(options, false), do: SystemOneInference.spec(options.config, options.ixway)

  # An explicit profile owns its prompt and catalog. Environment context
  # and verification after edits also require a personal state directory
  # (absent with --config none unless LMX_HOME is set).
  defp recipe(options, opts, context, web, elixir, profile?) do
    personal? = not profile? and not is_nil(options.host.state_dir)
    browser = BrowserSettings.spec(options, profile? or elixir_profile?(elixir), opts, context)

    Lemieux.Extensions.coding(context.model, context.provider,
      hooks: hooks(options, opts, context),
      mcp: mcp(options, context),
      # The CLI resolves these same two extensions below, after accounting
      # for profiles, disabled extensions and the context window.
      mcp_discovery: false,
      systemone_inference: false,
      profile: Keyword.get(opts, :profile),
      interactive: interactive?(options, context),
      web: web,
      browser: browser,
      elixir: elixir,
      workspace: workspace(opts),
      environment_context: environment_context(personal?, context.environment),
      # Reads nothing from the machine, so unlike verify it does not need a
      # state directory: `--config none` runs keep it too.
      continuation: if(not profile?, do: continuation(options)),
      # Says nothing without a limit, and `lmx run --max-requests` is one.
      budget: not profile?,
      verify: if(personal?, do: verify(options, checkpoints_dir(options), browser)),
      a2a: a2a(options),
      delegate: delegate?(options, context),
      cwd: context.cwd,
      subagent_options: Keyword.get(opts, :subagent_options, []),
      scout_model: Config.get(options.config, "scout_model"),
      scout_light_model: Config.get(options.config, "scout_light_model"),
      scout_exposure: scout_exposure(options)
    )
  end

  # Keep context.cwd for host storage and tool dispatch. A model copied that
  # path into a shell command and lost a turn because only the bind mount
  # exists inside the container. The prompt needs the path the shell sees.
  defp environment_context(true, {Lemieux.CLI.Learning.Container, %{workdir: cwd}})
       when cwd in ["/workspace", "/app"],
       do: [tool_cwd: cwd]

  defp environment_context(personal?, _environment), do: personal?

  # The Elixir profile replaces the catalog with the evaluation tool; the
  # search and plan tools beside it would widen the one narrow mode.
  defp catalog?(context, elixir, profile?),
    do: not profile? and context.new? and not elixir_profile?(elixir)

  defp with_lmx_equipment(recipe, options, context, catalog?, memory) do
    # Recorded module tools include todo. Append the configured browser
    # after them both on first assembly and on resume so ACP clients see
    # the same tool order after closing and reloading a session.
    {browser, recipe} = Keyword.pop(recipe, :browser)

    recipe
    |> insert_after([:hooks], config_hooks: config_hooks(options, context))
    |> insert_after([:config_hooks, :hooks], permissions: permissions_spec(options, context))
    |> insert_after(@equipment_anchors,
      search: if(catalog?, do: Search),
      apply_patch: if(catalog?, do: {ApplyPatch, model: context.model}),
      planning: if(catalog?, do: Lemieux.Extensions.Planning),
      browser: browser,
      # Composition begins here so a resume reconstructs memory from the
      # current grant and the workspace may still narrow its catalog.
      agent_memory: memory
    )
  end

  defp elixir_profile?(nil), do: false
  defp elixir_profile?({_module, opts}), do: Keyword.get(opts, :profile, true)

  defp disabled(options), do: MapSet.new(Config.get(options.config, "disabled_extensions", []))

  # Places `entries` after the last of `anchors` present in `recipe`, or at
  # the front when none is: hooks first, then the policy that reads what they
  # decided.
  defp insert_after(recipe, anchors, entries) do
    index =
      recipe
      |> Enum.with_index()
      |> Enum.filter(fn {{name, _spec}, _index} -> name in anchors end)
      |> Enum.map(fn {_entry, index} -> index + 1 end)
      |> Enum.max(fn -> 0 end)

    {before, rest} = Enum.split(recipe, index)
    before ++ entries ++ rest
  end

  # Where checkpoints are recorded, the check is recorded with them, so
  # `/undo` takes back what it changed along with the turn's edits
  # (`Lemieux.Extensions.Verify`, "Inside the undo net"); withholding
  # `checkpoints` withholds that too.
  @doc "Resolves verification options for startup or an interactive browser change."
  @spec verify(options :: Options.t(), checkpoints :: Path.t() | nil, browser :: tuple() | nil) ::
          keyword() | nil
  def verify(options, checkpoints, browser) do
    case Config.get(options.config, "verify", true) do
      false ->
        nil

      %{"enabled" => false} ->
        nil

      %{"browser" => _} when is_nil(browser) ->
        nil

      %{"browser" => %{"name" => name, "plan" => plan}} = settings ->
        settings
        |> verify_options()
        |> Keyword.put(:browser, {name, plan, elem(browser, 1)})
        |> with_checkpoints(checkpoints)

      %{} = settings ->
        settings |> verify_options() |> with_checkpoints(checkpoints)

      _true ->
        with_checkpoints([], checkpoints)
    end
  end

  defp with_checkpoints(verify_options, nil), do: verify_options
  defp with_checkpoints(verify_options, dir), do: Keyword.put(verify_options, :checkpoints, dir)

  defp verify_options(settings) do
    [
      command: Map.get(settings, "command", :auto),
      max_continuations: Map.get(settings, "max_continuations"),
      timeout_ms: Map.get(settings, "timeout_ms")
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp continuation(options) do
    case Config.get(options.config, "continuation", true) do
      false ->
        nil

      %{"enabled" => false} ->
        nil

      %{} = settings ->
        [
          max_continuations: Map.get(settings, "max_continuations"),
          max_output_continuations: Map.get(settings, "max_output_continuations"),
          completion_check: Map.get(settings, "completion_check")
        ]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      _true ->
        true
    end
  end

  defp a2a(options) do
    case Config.get(options.config, "a2a_peers", %{}) do
      peers when map_size(peers) == 0 ->
        nil

      peers ->
        {Lemieux.Extensions.A2A, peers: peers, commands: [Lemieux.Conversation.Command.A2A]}
    end
  end

  # An explicit `hooks:` from the host is the host's policy and wins over a
  # file named on the command line, as it always has.
  defp hooks(%Options{hooks_config: path}, opts, context) do
    if is_binary(path) and not Keyword.has_key?(opts, :hooks),
      do: {HooksExtension, file: path, credentials: context.credentials}
  end

  # The config file's `"hooks"`, in lmx's versioned form or Claude Code's
  # settings form: the person's own policy, so it is applied as a second
  # source beside `--hooks` rather than instead of it.
  defp config_hooks(options, context) do
    case Config.get(options.config, "hooks") do
      %{} = hooks when map_size(hooks) > 0 ->
        {HooksExtension, config: hooks, credentials: context.credentials}

      _none ->
        nil
    end
  end

  # Servers from three places, each marked with where it came from, which
  # decides what its `${VAR}` references may read (`Lemieux.MCP.expand/2`):
  #
  #   * `--mcp-config FILE` — explicit, and started as named;
  #   * the config file's `"mcp_servers"` — the person's own;
  #   * the repository's `.mcp.json` — only for a new session (a resume keeps
  #     the servers its transcript recorded), and only once trusted: the
  #     extension holds back servers nobody has approved and the screen asks.
  #     With no state directory there is nowhere to remember an approval, so
  #     only `--project-mcp` starts them; `Runtime.notices/3` says so.
  defp mcp(options, context) do
    explicit = if is_binary(options.mcp_config), do: [options.mcp_config], else: []
    personal = personal_mcp_servers(options.config)
    project = project_mcp_dir(options, context)

    if explicit == [] and personal == [] and is_nil(project) do
      nil
    else
      {MCPExtension,
       files: explicit,
       servers: personal,
       project: project,
       trust: options.host.state_dir,
       trusted?: options.host.project_mcp_trusted}
    end
  end

  defp personal_mcp_servers(config) do
    case Config.get(config, "mcp_servers", %{}) do
      servers when map_size(servers) == 0 -> []
      servers -> MCPConfig.parse(servers, source: "personal")
    end
  end

  @doc "Lists the configured MCP names that take precedence over project servers."
  @spec claimed_mcp_names(options :: Options.t()) :: [String.t()]
  def claimed_mcp_names(%Options{} = options),
    do: Enum.map(personal_mcp_servers(options.config), & &1["name"])

  defp project_mcp_dir(%Options{mcp_config: nil} = options, %{new?: true, cwd: cwd}) do
    if Discovery.project_mcp_config(cwd) != nil and
         (options.host.state_dir != nil or options.host.project_mcp_trusted),
       do: cwd
  end

  defp project_mcp_dir(_options, _context), do: nil

  # Schemas are hidden only while the servers' tools would crowd the request;
  # below the threshold they are offered as usual (`Lemieux.Extensions.MCPDiscovery`).
  defp with_discovery(recipe, options, disabled) do
    mode = Config.get(options.config, "mcp_discovery", "auto")

    if Keyword.has_key?(recipe, :mcp) and mode != "off" and
         not MapSet.member?(disabled, "mcp_discovery") do
      opts =
        [mode: String.to_existing_atom(mode)] ++
          if(options.context_window, do: [context_window: options.context_window], else: [])

      recipe ++ [mcp_discovery: {MCPDiscovery, opts}]
    else
      recipe
    end
  end

  defp checkpoints(options, _context) do
    case checkpoints_dir(options, MapSet.new()) do
      nil -> nil
      dir -> {Checkpoints, dir: dir, git: true}
    end
  end

  @doc "Returns the host checkpoint directory when the extension is enabled."
  @spec checkpoints_dir(options :: Options.t()) :: Path.t() | nil
  def checkpoints_dir(options), do: checkpoints_dir(options, disabled(options))

  defp checkpoints_dir(%Options{host: %{state_dir: nil}}, _disabled), do: nil

  defp checkpoints_dir(%Options{host: %{state_dir: dir}}, disabled) do
    unless MapSet.member?(disabled, "checkpoints"), do: Path.join(dir, "checkpoints")
  end

  @doc false
  @spec browser_policy(options :: Options.t(), opts :: keyword(), context :: map()) ::
          {:ok, Harness.t()} | {:error, term()}
  def browser_policy(options, opts, context) do
    base =
      Harness.new(
        hooks: Keyword.get(opts, :hooks, []),
        environment: context.environment,
        tools: []
      )

    specs = [
      hooks(options, opts, context),
      config_hooks(options, context),
      direct_browser_permissions(permissions_spec(options, context), options, context)
    ]

    Harness.assemble(base, Enum.reject(specs, &is_nil/1))
  end

  # The person explicitly invoking a local check grants just its browser
  # tools, in the default auto mode only. Ask and deny rules still win.
  # An agent session never gets this allowance.
  defp direct_browser_permissions({Permissions, spec} = original, options, context) do
    direct = options.argv == ["doctor"] or Keyword.has_key?(options.given, :browser_origin)

    if direct and Permissions.mode(context.permissions) == :auto do
      {Permissions, Keyword.update!(spec, :allow, &(BrowserActions.names() ++ &1))}
    else
      original
    end
  end

  defp direct_browser_permissions(nil, _, _), do: nil

  defp permissions_spec(_options, %{permissions: nil}), do: nil

  defp permissions_spec(options, %{permissions: handle} = context) do
    rules = Config.get(options.config, "permissions", %{})

    [
      handle: handle,
      allow: Map.get(rules, "allow", []),
      deny: Map.get(rules, "deny", []),
      ask: Map.get(rules, "ask", [])
    ]
    |> then(fn spec ->
      # Nobody can answer in `lmx run`: a call that would ask is refused,
      # unless the file said otherwise.
      if context.interactive?,
        do: spec,
        else: Keyword.put(spec, :non_interactive, non_interactive(rules))
    end)
    |> then(&{Permissions, &1})
  end

  defp non_interactive(%{"non_interactive" => "allow"}), do: :allow
  defp non_interactive(_rules), do: :deny

  # `ask_user` is equipment for a new catalog. A resume keeps the catalog its
  # transcript recorded — a session started by `lmx run` and resumed here does
  # not gain the tool by being looked at — so the extension applies only when
  # the catalog is being equipped anyway: a new session, a transcript that
  # recorded no tools, or `--elixir` replacing them.
  defp interactive?(%Options{given: given}, %{interactive?: true} = context) do
    context.new? or given[:elixir] == true or not Map.has_key?(context.recorded, "tools")
  end

  defp interactive?(_options, _context), do: false

  # A configured Brave key equips web research in this CLI host. Explicit
  # options can still disable search and fetch independently. The tools
  # re-equip a resume using the current host's route, but research guidance
  # only joins a new prompt: a resume keeps its recorded system text.
  defp web(%Options{web_search: nil, web_fetch: false}, _context), do: {:ok, nil}
  defp web(%Options{web_search: nil, web_fetch: true}, _context), do: {:ok, {Web, fetch: true}}

  defp web(%Options{web_search: "brave", web_fetch: fetch, config: config}, context) do
    with {:ok, api_key} <- web_search_api_key(config, "brave", "BRAVE_SEARCH_API_KEY") do
      backend = Brave.new(api_key: api_key)

      {:ok,
       {Web,
        search: {Brave, backend},
        search_cost_usd: Brave.request_cost_usd(backend),
        fetch: fetch,
        guide: context.new?}}
    end
  end

  # An explicitly empty environment variable disables the saved Brave key
  # so an old file cannot silently re-enable it for this process.
  defp web_search_api_key(config, provider, name) do
    case System.get_env(name) || Config.web_search_api_key(config, provider) do
      value when is_binary(value) and value != "" ->
        {:ok, value}

      _missing ->
        {:error,
         "--web-search #{provider} needs #{name} or web_search_providers.#{provider}.api_key in config.json"}
    end
  end

  # `--elixir` narrows the catalog to the evaluation tool and brings the
  # commands that go with it (`/elixir`, `/attach`, `/detach`). A resume
  # narrows only when the flag was typed: the resolved value is a default,
  # and a default does not rewrite a transcript.
  #
  # Without the flag, offer the commands in an interactive Elixir project
  # so /elixir can switch profiles. Look for mix.exs in up to 20 directories
  # from the working directory through the repository root.
  # `"disabled_extensions": ["elixir"]` withholds them in Elixir projects too.
  defp elixir(options, context) do
    cond do
      elixir_requested?(options, context) ->
        {Lemieux.Extensions.Elixir, commands: Builtin.elixir()}

      context.interactive? and elixir_project?(context.cwd) ->
        {Lemieux.Extensions.Elixir, profile: false, commands: Builtin.elixir()}

      true ->
        nil
    end
  end

  defp elixir_requested?(%Options{elixir: true}, %{new?: true}), do: true
  defp elixir_requested?(%Options{given: given}, %{new?: false}), do: given[:elixir] == true
  defp elixir_requested?(_options, _context), do: false

  defp elixir_project?(cwd), do: cwd |> Path.expand() |> elixir_project?(20)

  defp elixir_project?(_dir, 0), do: false

  defp elixir_project?(dir, depth) do
    cond do
      File.regular?(Path.join(dir, "mix.exs")) -> true
      File.exists?(Path.join(dir, ".git")) -> false
      Path.dirname(dir) == dir -> false
      true -> elixir_project?(Path.dirname(dir), depth - 1)
    end
  end

  defp workspace(opts) do
    case Keyword.get(opts, :workspace) do
      %Discovery{} = workspace -> {Workspace, workspace: workspace}
      _none -> nil
    end
  end

  # Explicit delegation or a configured scout makes the schema visible immediately.
  defp scout_exposure(options) do
    configured =
      Enum.any?(
        ~w(delegate scout_model scout_light_model),
        &(Config.get(options.config, &1) not in [false, nil])
      )

    if options.given[:delegate] == true or configured or
         System.get_env("LMX_DELEGATE") in ~w(1 true yes), do: 0, else: 3
  end

  # A default for new sessions must not enable delegation on a resume.
  defp delegate?(%Options{delegate: delegate?}, %{new?: true}), do: delegate?
  defp delegate?(%Options{given: given}, _context), do: given[:delegate] == true
end
