defmodule Lemieux.CLI.Runtime.Environment do
  @moduledoc false

  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Extensions, as: LoadedExtensions
  alias Lemieux.CLI.OAuth
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime.ImplicitSandbox
  alias Lemieux.CLI.Runtime.Recipe
  alias Lemieux.CLI.Runtime.SecretPaths
  alias Lemieux.Environment.Credentials
  alias Lemieux.Environment.Local
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Extensions.MCP, as: MCPExtension
  alias Lemieux.Extensions.Permissions
  alias Lemieux.Extensions.Workspace.Discovery
  alias Lemieux.MCP.Auth
  alias Lemieux.MCP.Auth.Store, as: AuthStore
  alias Lemieux.MCP.Auth.Store.File, as: FileStore
  alias Lemieux.MCP.Config, as: MCPConfig
  alias Lemieux.MCP.Trust

  @doc "Builds or reuses the shared permission handle for this invocation."
  @spec permissions(options :: Options.t(), opts :: keyword()) ::
          {:ok, Permissions.Handle.t() | nil} | {:error, String.t()}
  def permissions(%Options{} = options, opts) when is_list(opts) do
    case {Keyword.get(opts, :permissions), options.host.permission_mode} do
      {%Permissions.Handle{} = handle, _mode} -> {:ok, handle}
      {_none, mode} when mode in [nil, "off"] -> {:ok, nil}
      {_none, mode} -> Permissions.new(mode: mode, store: permission_store(options, opts))
    end
  end

  @doc "Returns the credential policy used for commands, hooks, eval, and MCP stdio servers."
  @spec credential_policy(options :: Options.t(), opts :: keyword()) :: Credentials.policy()
  def credential_policy(%Options{config: config}, _opts) do
    if Config.get(config, "scrub_credentials", true) == false,
      do: :inherit,
      else: {:scrub, Config.get(config, "credential_allowlist", [])}
  end

  @doc "Builds the local or sandboxed execution environment for a session."
  @spec build(options :: Options.t(), opts :: keyword(), store :: Lemieux.Store.t()) ::
          {:ok, Lemieux.Environment.t()} | {:error, String.t()}
  def build(%Options{} = options, opts, store) when is_list(opts) do
    case Keyword.fetch(opts, :environment) do
      {:ok, environment} -> {:ok, environment}
      :error -> local_environment(options, opts, store)
    end
  end

  @doc "Collects startup notices for config warnings, hermetic MCP, and implicit sandbox fallback."
  @spec notices(options :: Options.t(), opts :: keyword(), context :: map()) :: [String.t()]
  def notices(%Options{} = options, opts, context) when is_list(opts) and is_map(context) do
    Config.warnings(options.config) ++
      hermetic_mcp_notice(options, context) ++
      sandbox_notice(options, opts, context)
  end

  @doc "Returns pending repository MCP trust metadata for the TUI prompt, if any."
  @spec mcp_trust(options :: Options.t(), context :: map()) :: map() | nil
  def mcp_trust(%Options{mcp_config: nil, host: %{state_dir: dir}} = options, %{
        new?: true,
        cwd: cwd
      })
      when is_binary(dir) do
    unless options.host.project_mcp_trusted do
      claimed = Recipe.claimed_mcp_names(options)

      case MCPExtension.project_trust(cwd, dir, except: claimed) do
        nil -> nil
        pending -> Map.merge(pending, %{store: dir, cwd: cwd, except: claimed})
      end
    end
  end

  def mcp_trust(_options, _context), do: nil

  @doc "Builds MCP connection options, including credential policy and trusted env vars."
  @spec mcp_connect_opts(options :: Options.t(), context :: map()) :: keyword()
  def mcp_connect_opts(%Options{} = options, context) when is_map(context) do
    [
      interactive_auth: false,
      credentials: context.credentials,
      allow_env: approved_env(options, context)
    ]
  end

  @doc "Builds the MCP OAuth configuration for `options`."
  @spec auth(options :: Options.t(), redirect_opts :: keyword()) :: Auth.t()
  def auth(%Options{} = options, redirect_opts \\ []) when is_list(redirect_opts) do
    Auth.new(
      store: credential_store(options.credentials),
      redirect_uri: "http://127.0.0.1:#{options.oauth_callback_port}/callback",
      redirect: fn url, uri -> OAuth.redirect(url, uri, redirect_opts) end,
      clients: options.oauth_clients,
      # What a person reads on the consent screen. No `client_id_metadata_url` yet:
      # CIMD needs a JSON document hosted at a stable HTTPS URL somebody owns, which is
      # a commitment rather than a line of code. Until then `lmx` registers dynamically
      # where it can and takes a hand-made client id where it cannot.
      client_name: "lmx"
    )
  end

  @doc "Builds the MCP OAuth token file store, migrating the legacy default path when applicable."
  @spec credential_store(path :: Path.t()) :: AuthStore.t()
  def credential_store(path) when is_binary(path) do
    if path == OAuth.default_store(),
      do: FileStore.new(path, migrate_from: OAuth.legacy_store()),
      else: FileStore.new(path)
  end

  defp permission_store(%Options{host: %{state_dir: nil}}, _opts), do: nil

  defp permission_store(%Options{host: %{state_dir: dir}}, opts) do
    workspace = opts |> Keyword.get_lazy(:cwd, &File.cwd!/0) |> Path.expand()
    digest = :crypto.hash(:sha256, workspace) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    Path.join([dir, "permissions", digest <> ".json"])
  end

  defp local_environment(options, opts, store) do
    settings = sandbox_settings(options)

    access =
      if settings in [nil, :auto] do
        ImplicitSandbox.parent_access(
          opts[:permissions],
          Keyword.get_lazy(opts, :cwd, &File.cwd!/0)
        )
      end

    local = Local.new(credentials: credential_policy(options, opts), parent_access: access)

    case settings do
      nil ->
        {:ok, local}

      :auto ->
        activation = ImplicitSandbox.activation(opts[:permissions])

        case sandbox_environment(options, opts, store, local, activation) do
          {:ok, sandbox} -> {:ok, sandbox}
          {:error, _unavailable} -> {:ok, local}
        end

      settings ->
        sandbox_environment(options, opts, store, local, settings)
    end
  end

  # Only the implicit default may fall back. `auto` then asks before commands;
  # an explicit sandbox request still fails closed when construction fails.
  defp sandbox_environment(options, opts, store, local, settings) do
    cwd = Keyword.get_lazy(opts, :cwd, &File.cwd!/0)
    root = Keyword.get_lazy(opts, :extensions_dir, &LoadedExtensions.default_root/0)
    secrets = SecretPaths.paths(options, store, cwd, root)

    settings
    |> Keyword.put(:inner, local)
    |> Keyword.update(:hidden, secrets, &(&1 ++ secrets))
    |> Sandbox.new()
    |> case do
      {:ok, sandbox} -> {:ok, sandbox}
      {:error, reason} -> {:error, "the sandbox could not start: #{reason}"}
    end
  end

  defp sandbox_settings(%Options{host: %{sandbox: false}}), do: nil

  defp sandbox_settings(%Options{host: %{sandbox: flag}, config: config} = options) do
    case {flag, Config.get(config, "sandbox")} do
      {true, %{} = settings} -> sandbox_options(settings)
      {true, _other} -> []
      {nil, true} -> []
      {nil, false} -> nil
      {nil, %{"enabled" => false}} -> nil
      {nil, %{} = settings} -> sandbox_options(settings)
      {nil, _unset} -> default_sandbox(options)
    end
  end

  defp default_sandbox(%Options{host: %{permission_mode: mode}})
       when mode in [nil, "off", "full_auto", "bypassPermissions"],
       do: nil

  defp default_sandbox(_options), do: :auto

  defp sandbox_options(settings) do
    [
      backend: settings |> Map.get("backend", "auto") |> String.to_existing_atom(),
      network: Map.get(settings, "network"),
      localhost: Map.get(settings, "localhost"),
      writable: settings |> Map.get("writable", []) |> Enum.map(&Path.expand/1),
      hidden: settings |> Map.get("hidden", []) |> Enum.map(&Path.expand/1)
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp sandbox_notice(options, opts, context) do
    if Keyword.has_key?(opts, :environment) or sandbox_settings(options) != :auto or
         Sandbox.sandboxed?(context.environment) do
      []
    else
      [
        "No OS sandbox is active. Workspace file edits are automatic; " <>
          "commands and external capabilities require approval."
      ]
    end
  end

  defp hermetic_mcp_notice(
         %Options{mcp_config: nil, host: %{state_dir: nil}} = options,
         %{new?: true} = context
       ) do
    if Discovery.project_mcp_config(context.cwd) != nil and not options.host.project_mcp_trusted,
      do: [
        "The repository's MCP servers were not started: with --config none there is no " <>
          "record of trusting them. Pass --project-mcp to start them for this run."
      ],
      else: []
  end

  defp hermetic_mcp_notice(_options, _context), do: []

  defp approved_env(%Options{host: %{state_dir: dir}} = options, %{new?: true, cwd: cwd})
       when is_binary(dir) do
    claimed = Recipe.claimed_mcp_names(options)

    with file when is_binary(file) <- Discovery.project_mcp_config(cwd),
         {:ok, servers} <- MCPConfig.read(file, source: "project") do
      servers = Enum.reject(servers, &(&1["name"] in claimed))
      Trust.allowed_env(dir, Path.dirname(file), servers)
    else
      _nothing -> []
    end
  end

  defp approved_env(_options, _context), do: []
end
