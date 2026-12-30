defmodule Lemieux.CLI.Teams do
  @moduledoc false

  alias Lemieux.Agent.Team.Delivery
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Runtime.Provider, as: RuntimeProvider
  alias Lemieux.Conversation.Command
  alias Lemieux.Environment
  alias Lemieux.Environment.Local
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Extensions.Checkpoints
  alias Lemieux.Extensions.Permissions
  alias Lemieux.Extensions.Permissions.Rule
  alias Lemieux.Extensions.Team
  alias Lemieux.Extensions.Workflow
  alias Lemieux.Harness
  alias Lemieux.Prompt
  alias Lemieux.Session
  alias Lemieux.Tool
  alias Lemieux.Tool.Override
  alias Lemieux.Tool.Profile
  alias Lemieux.Tools

  @doc "Refuses incompatible requests before assembling a session."
  @spec validate(parsed :: keyword(), config :: Config.t(), delegate? :: boolean()) ::
          :ok | {:error, String.t()}
  def validate(parsed, config, delegate?) do
    cond do
      parsed[:swarm] == true and parsed[:team] == false ->
        {:error, "--swarm requires Teams. Remove --no-team."}

      explicit?(parsed) and (not delegate? or disabled?(config)) ->
        {:error, "--team and --swarm require enabled delegation and Teams."}

      explicit?(parsed) and
          Enum.any?([:agent, :elixir, :build_ext, :extension_profile], &parsed[&1]) ->
        {:error, "--team and --swarm require the ordinary coding catalog."}

      true ->
        :ok
    end
  end

  defp explicit?(given), do: given[:team] == true or given[:swarm] == true

  defp disabled?(config) do
    disabled = Config.get(config, "disabled_extensions", [])
    "delegation" in disabled or "teams" in disabled or Config.get(config, "teams") == false
  end

  @doc "Keeps the mounted team's inbox and completion checks after a host hook override."
  @spec with_delivery(opts :: keyword(), harness :: Harness.t()) :: keyword()
  def with_delivery(opts, harness) do
    # A host can replace the assembled hooks both at preparation and at start.
    # Losing these two callbacks leaves reports visible in the journal while
    # the lead can conclude without ever seeing them. Keep host policy first.
    if Keyword.has_key?(opts, :hooks) and
         Enum.any?(harness.applied, &(&1["module"] == inspect(Team))) do
      Keyword.update!(opts, :hooks, &Delivery.hooks/1)
    else
      opts
    end
  end

  @doc "Rebuilds live policy from this host. A resume can withhold Teams but never grant it by accident."
  @spec spec(options :: struct(), opts :: keyword(), context :: map(), restricted? :: boolean()) ::
          nil | {module(), keyword()}
  def spec(options, opts, context, restricted?) do
    if eligible?(options, opts, context, restricted?) do
      config = Config.get(options.config, "teams", %{})
      settings = if is_map(config), do: config, else: %{}
      settings = if options.given[:swarm], do: Map.put(settings, "mode", "swarm"), else: settings
      authorize = authorization(options, context)
      workspace = workspace(options, context)

      {Team,
       [
         settings: settings,
         explicit: explicit?(options.given),
         guidance: guidance?(options, opts, context),
         commands: [Command.Team],
         prepare: &RuntimeProvider.prepare/2,
         authorize: authorize,
         workspace: workspace
       ]}
    end
  end

  # A replacement prompt is complete in its own right. Keep the tools
  # available without appending instructions, including on cold resume.
  defp guidance?(options, opts, context) do
    not Keyword.has_key?(opts, :system) and is_nil(options.given[:system]) and
      default_prompt?(options, context)
  end

  defp default_prompt?(options, %{new?: true}), do: is_nil(options.system)

  defp default_prompt?(_options, %{recorded: %{"harness_assembly" => %{"system" => base}}}),
    do: base == Prompt.default()

  defp default_prompt?(_options, _context), do: false

  defp eligible?(options, opts, context, restricted?) do
    options.delegate and not restricted? and not disabled?(options.config) and
      opts[:teams] != false and
      options.given[:team] != false and not Keyword.has_key?(opts, :tools) and
      (context.new? or explicit?(options.given) or recorded?(context.recorded))
  end

  defp recorded?(%{"harness_assembly" => %{"extensions" => extensions}}) when is_list(extensions),
    do: inspect(Team) in extensions

  defp recorded?(_), do: false

  # Preparing a session and running explain must never create a worktree.
  # Only a local Git root can later provide the isolated snapshot and checks.
  defp workspace(options, %{environment: env, cwd: cwd}) do
    if match?({:ok, _}, Environment.local_files(env)) and File.exists?(Path.join(cwd, ".git")) and
         not match?({Sandbox, %{read_only: true}}, env) do
      storage(options.host.state_dir, Sandbox.real(cwd))
    end
  end

  # A project-local --config can put state_dir inside the very tree a
  # writer would copy. The manager creates a private, unique directory
  # beneath the selected parent only after a writer has been granted.
  defp storage(state_dir, root) do
    preferred = if state_dir, do: Path.join(state_dir, "teams")

    [preferred, System.tmp_dir()]
    |> Enum.reject(&is_nil/1)
    |> Enum.find_value(fn path ->
      unless Sandbox.within?(Sandbox.real(path), root), do: [directory: path]
    end)
  end

  defp authorization(options, context) do
    rules = Config.get(options.config, "permissions", %{})
    policy = Map.take(context, [:permissions, :cwd, :environment])

    case Rule.parse_all(Map.get(rules, "deny", []) ++ Map.get(rules, "ask", [])) do
      {:ok, restricted} ->
        fn action, request -> authorize(action, request, policy, restricted) end

      {:error, _} ->
        fn _, _ -> :deny end
    end
  end

  defp authorize(:start, %{parent: parent}, _policy, _rules), do: enabled(parent, ["team"])

  defp authorize(:tool, %{parent: parent, call: call, cwd: cwd, paths: paths}, policy, rules) do
    required = if call.name == "team", do: [], else: [call.name]

    with :ok <- enabled(parent, required ++ needed(paths)),
         :ok <- writable(paths, policy) do
      if paths != [] and restricted_call?(call, cwd, policy, rules), do: :deny, else: :ok
    end
  end

  defp authorize(action, %{parent: parent, paths: paths} = request, policy, rules) do
    with :ok <- enabled(parent, needed(paths) ++ Map.get(request, :tools, [])),
         :ok <- writable(paths, policy) do
      if action in [:spawn, :integrate] and Enum.any?(paths, &restricted?(&1, policy, rules)),
        do: :deny,
        else: :ok
    end
  end

  defp writable([], _policy), do: :ok
  defp writable(_paths, %{permissions: nil}), do: :ok

  defp writable(_paths, %{permissions: handle}),
    do: if(Permissions.mode(handle) == :read_only, do: :deny, else: :ok)

  @writer_tools ~w(team team_write read edit write)
  defp needed([]), do: ["team"]
  defp needed(_paths), do: @writer_tools

  @doc "Checks the prepared catalog without acquiring a lease or probing the checkout."
  @spec writer_granted?(prepared :: map()) :: boolean()
  def writer_granted?(%{harness: harness} = prepared) do
    tools = Map.new(harness.tools || [], &{Tool.name(&1), &1})
    profile = Profile.new(harness.tool_profile)
    disabled = harness.disabled_tools || []

    enabled =
      for {name, tool} <- tools, name not in disabled, Profile.allowed?(profile, tool), do: name

    permissions = prepared[:permissions]

    (is_nil(permissions) or Permissions.mode(permissions) != :read_only) and
      granted?(@writer_tools, tools, enabled)
  end

  defp enabled(parent, names) do
    enabled = for %{name: name, enabled?: true} <- Session.tool_status(parent), do: name
    tools = Map.new(Session.tools(parent), &{Tool.name(&1), &1})

    # A human handoff can wake an idle member after /plan or /review.
    # The child's hooks see its own workflow, so check the lead's current
    # authority for delegation on every dispatch and tool grant as well.
    name = if "team_write" in names, do: "team_write", else: "team"

    if granted?(names, tools, enabled) and
         Workflow.check(%{name: name}, %{session: parent}) == :allow,
       do: :ok,
       else: :deny
  end

  defp granted?(names, tools, enabled) do
    Enum.all?(names, fn name ->
      # The stock GPT-5 catalog replaces edit with apply_patch. A disabled
      # edit in a catalog that includes both still takes precedence.
      effective =
        if name == "edit" and not Map.has_key?(tools, "edit"), do: "apply_patch", else: name

      effective in enabled and granted?(effective, tools[effective])
    end)
  end

  # A tool replaced by a host may enforce its own file or editor policy.
  # Reusing its name is insufficient authority to offer the native tool.
  defp granted?(name, %Override{before: nil, after: nil, name: nil, schema: nil, tool: tool}),
    do: granted?(name, tool)

  defp granted?(name, %Override{} = tool) do
    inner = Checkpoints.unwrap(tool)
    inner != tool and granted?(name, inner)
  end

  defp granted?("team", %{__struct__: Team.Tool, role: :lead}), do: true
  defp granted?("team_write", %{__struct__: Team.Tool, role: :writer}), do: true
  defp granted?("read", Tools.Read), do: true
  defp granted?("grep", Tools.Grep), do: true
  defp granted?("glob", Tools.Glob), do: true
  defp granted?("write", Tools.Write), do: true
  defp granted?("edit", Tools.Edit), do: true
  defp granted?("apply_patch", Tools.ApplyPatch), do: true
  defp granted?(_, _), do: false

  # A writer may use an absolute path in its own snapshot. Check both
  # spellings of the corresponding file in the lead's working directory.
  defp restricted_call?(%{arguments: %{"path" => path}} = call, cwd, policy, rules) do
    case Local.confined(cwd, path) do
      {:ok, full} ->
        Enum.any?([Local.relative_inside(path, cwd), Path.relative_to(full, cwd)], fn relative ->
          Rule.hits?(rules, put_in(call.arguments["path"], relative), policy) or
            (call.name == "edit" and
               Rule.hits?(rules, %{name: "apply_patch", arguments: %{"path" => relative}}, policy))
        end)

      _ ->
        true
    end
  end

  defp restricted_call?(call, _cwd, policy, rules), do: Rule.hits?(rules, call, policy)

  defp restricted?(path, context, rules) do
    Sandbox.protected?(context.environment, context.cwd, path) or
      Enum.any?(~w(read write edit apply_patch), fn name ->
        Rule.hits?(rules, %{name: name, arguments: %{"path" => path}}, context)
      end)
  end
end
