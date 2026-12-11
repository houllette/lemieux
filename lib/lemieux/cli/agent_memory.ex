defmodule Lemieux.CLI.AgentMemory do
  @moduledoc false

  alias Lemieux.CLI.Config
  alias Lemieux.Conversation.Command
  alias Lemieux.Environment.{Local, Sandbox}
  alias Lemieux.Extensions.AgentMemory
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Extensions.Workspace.Containment
  alias Lemieux.Tools

  @modes %{"off" => :off, "session" => :session, "project" => :project}

  @spec mode(parsed :: keyword(), config :: Config.t(), command :: atom() | nil) ::
          {:ok, :off | :session | :project} | {:error, String.t()}
  def mode(parsed, config, command) when command in [nil, :tui, :run, :explain] do
    name = Keyword.get(parsed, :agent_memory, Config.get(config, "agent_memory", "off"))
    keys = Keyword.get_values(parsed, :recall_key)

    with {:ok, mode} <- Map.fetch(@modes, name),
         :ok <- check_keys(mode, keys) do
      {:ok, mode}
    else
      :error -> {:error, "--agent-memory expects off, session or project"}
      error -> error
    end
  end

  def mode(_parsed, _config, _command), do: {:ok, :off}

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

  @spec spec(options :: struct(), opts :: keyword(), context :: map(), profile? :: boolean()) ::
          {:ok, Lemieux.Extension.spec() | nil} | {:error, String.t()}
  def spec(options, opts, context, profile?) do
    mode = Map.get(options.host, :agent_memory, :off)
    keys = Keyword.get_values(options.given, :recall_key)
    disabled = Config.get(options.config, "disabled_extensions", [])

    cond do
      mode == :off ->
        {:ok, nil}

      "agent_memory" in disabled ->
        withheld(keys, "agent_memory is disabled")

      profile? or Keyword.has_key?(opts, :tools) or narrow_catalog?(context) ->
        withheld(keys, "the host supplied a replacement tool catalog")

      mode == :session ->
        {:ok, extension(:session, nil, [])}

      true ->
        project(options.host.state_dir, context, keys)
    end
  end

  # Earlier transcripts do not record why a host chose a reduced catalog.
  # Treat a missing stock tool as a deliberate restriction on that session.
  defp narrow_catalog?(%{new?: false, recorded: recorded}) do
    names = get_in(recorded, ["harness_assembly", "tools"]) || recorded["tools"]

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

  defp project(state, context, keys) do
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
        {:ok, extension(:project, directory, keys)}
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
  @spec storage_root(extension :: Lemieux.Extension.spec() | nil) :: Path.t() | nil
  def storage_root({AgentMemory, opts}) do
    if dir = opts[:directory], do: Path.dirname(dir)
  end

  def storage_root(nil), do: nil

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

  defp extension(mode, directory, keys),
    do:
      {AgentMemory,
       mode: mode, directory: directory, recall_keys: keys, commands: [Command.AgentMemory]}
end
