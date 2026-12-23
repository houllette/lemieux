defmodule Lemieux.CLI.Config do
  @moduledoc """
  Optional personal host settings from `~/.lmx/config.json`.

  This is JSON data, never executable Elixir or workspace-discovered policy.
  An absent default file is created with ordinary defaults; a malformed file or missing
  explicitly selected file is an error. Silently ignoring a broken router
  setting could send a request directly to a vendor.

  Routing precedence is an explicit flag choice, then environment, then the
  file. `--router direct` disables a saved Ixway route without deleting it;
  `--router NAME` selects Codex Pooler or a route an extension registers
  (`Lemieux.CLI.Routes`), by the name its models carry, and starts on that
  route's default unless a model is named. The file selects such a route
  the way it selects any provider: `"model": "NAME:ID"`, or
  `providers.NAME.model`. Whether the name is registered is the runtime's to
  check, once the extensions are loaded; here it is only a well-formed name.
  The file's model and system prompt are defaults for new conversations;
  only actual flags enter `Options.given` and override a resumed transcript.

  Credentials stay in private host state. Files containing keys must have
  owner-only permissions, and no config file may be writable by group/others.
  Errors describe the field rather than quoting JSON or parser snippets.

  Search credentials live in `"web_search_providers"`, separately from model
  `"providers"`: a search key must never become an inference credential or a
  TUI model-provider choice. The CLI uses a configured Brave key to equip its
  research tools by default; `"web_search": "none"` disables that route without
  deleting the key. No request is sent until the agent calls a web tool.

  System One models follow the same shape. `"systemone_providers"` declares
  each provider once — the built-in `typesafe` and `ixway`, each limited to
  what it can use (TypeSafe's address is fixed, Ixway's key stays in the
  `ixway` section beside the gateway it opens), and any other name as a
  `base_url` that speaks `POST /v1/systemone` with an optional key, header
  set, model and tariff. `systemone_provider` selects a shared default.
  A feature can override it by name. A compaction-only selection grants no
  other feature access to that provider. `Lemieux.CLI.SystemOne` resolves
  the choice. The step was called Jev compaction until it could reach any
  provider; `"jev_compaction"` is now refused with a sentence naming the new
  keys, since ignoring it would quietly switch the step off.

  Three keys are data that stand in for code, and are held to that line.
  `"extensions"` orders personal directory names and exact Hex selections.
  Neither form names a path or module. Only an installed manifest can
  identify executable code. `"disabled_extensions"` is a separate
  list of shipped recipe names to withhold. It never names a module or
  disables a host's own policy. `"themes"` is a map of palettes in
  `Lemieux.TUI.Theme`'s map form, validated here so every bad `group.slot`
  is named at startup rather than shrugged at when the screen draws; the
  `"theme"` that starts a sitting may then name one of them. `"keys"` is a
  map from key description to action name in `Lemieux.TUI.Keys`'s grammar,
  validated the same way, so every key that does not parse and every action
  that does not exist is named in the one sentence.

  ## Unknown fields are named, and most are only warnings

  A field this build does not know is named — with the closest known field
  when there is a plausible one — and ignored, rather than stopping every
  command: a file written for a newer `lmx`, or a typo in `"thme"`, is not a
  reason `lmx log` should refuse to run. Two kinds still fail, because
  ignoring them could change where requests go or what credentials a request
  carries: a field whose closest match is a routing or credential field
  (`"modle"`, `"ixwya"`, `"provider"`, `"system_one_compaction"`), and the
  retired `"api_keys"` and `"preferred_models"` maps, whose contents moved
  into `"providers"`, and `"jev_compaction"`, which became
  `"systemone_compaction"`. Inside
  a structured section (`"providers"`, `"ixway"`, `"permissions"`…) every
  unknown key fails, naming the section and the key, since those sections
  are small and a misspelt key there silently disables what it configured.
  `warnings/1` returns what was ignored; the hosts show it at startup.

  A value that is wrong names the field it is in, down to the key —
  `ixway.api_key`, `web_search_providers.brave.api_key` — and what the field
  takes, because a sentence that names only the section
  (`Invalid lmx config field: web_search_providers.`) sends the person
  through every key in it, one start at a time (issue #3).

  ## An empty key is a placeholder, not a credential

  An `api_key` that is empty or blank — `"api_key": ""`, left in the file
  while setting things up — is read as no key at all: named at startup like
  an unknown field, and dropped, so every later check sees the file without
  it. The runtime already treats an empty key as absent wherever it looks for
  one (`Lemieux.CLI.Models`, `Lemieux.CLI.Runtime`, System One compaction), so
  refusing the file for it protected nothing; it only kept the screen that
  saves a real key from opening. A key that spans lines, or is not text, is
  still an error, since that is never a placeholder. `put_provider_key/3`
  still refuses to save an empty key: writing a placeholder is not saving a
  credential.

  ## Writing

  `put_provider_key/3` and `put_model/2` are how the first-run screen saves
  what a person chose. They rewrite the whole file through a private
  temporary file and a rename, so a crash leaves the old file or the new one
  and never half of either, and the result is always mode 0600 because it may
  now hold a key. They refuse to write a file this module would then refuse
  to read.

  What the file never holds is a module. The status line, the follow-up
  hint, a tool's receipt, a slash command and the layout that places the
  screen's regions are code, and therefore an embedding host's option or an
  extension's to set on the harness — never a key here. A config file that
  named a module would be a config file that loads code, and
  `Lemieux.Extension.Profile` records why this file never resolves a module
  name to code.
  """

  alias Lemieux.CLI.Config.Validation
  alias Lemieux.CLI.Options
  alias Lemieux.Extension.Routes
  alias Lemieux.Ixway
  alias Lemieux.ModelSpec

  @derive {Inspect, only: []}
  defstruct settings: %{}, limits: [], path: nil, warnings: [], personal: false

  @type t :: %__MODULE__{
          settings: map(),
          limits: keyword(),
          path: Path.t() | nil,
          warnings: [String.t()],
          personal: boolean()
        }

  @fields ~w(version prompt_caching model providers base_url ixway system sessions_dir context_window web_search
             web_search_providers web_fetch mouse project_mcp delegate a2a_peers theme themes keys processing startup_animation extensions disabled_extensions
             auto_compaction compaction_window_cap compaction_price_tiers keep_recent_tokens summary_model summary_sections systemone_compaction systemone_inference
             systemone_provider systemone_providers max_turns max_requests max_cost_usd max_total_requests max_total_cost_usd scrub_credentials credential_allowlist hooks
             permissions sandbox mcp_servers mcp_discovery plugin_dirs marketplaces plugins
             extension_options scout_model scout_light_model verify continuation input_modalities notifications program_status_title rex_tab_name
             skills capture watches learning agent_memory memory_search)
  # A misspelling of one of these is refused rather than ignored: ignoring it
  # could send a request somewhere other than where the file meant, or
  # without the credential it meant to supply.
  @routing_fields ~w(model providers base_url ixway systemone_compaction systemone_inference
                     systemone_provider systemone_providers)
  @retired_fields %{
    "api_keys" => "keys now live in providers.NAME.api_key",
    "preferred_models" => "per-provider models now live in providers.NAME.model",
    "jev_compaction" =>
      "the step is now systemone_compaction (mode, provider and its budget), and each " <>
        "provider's key, address, model and tariff live in systemone_providers.NAME; " <>
        "the TypeSafe key is systemone_providers.typesafe.api_key",
    "jev_compaction_providers" => "providers now live in systemone_providers"
  }
  @doc false
  @spec fields() :: [String.t()]
  def fields, do: @fields

  @doc "Returns the optional personal configuration path."
  @spec default_path() :: Path.t()
  def default_path, do: Path.expand("~/.lmx/config.json")

  @doc "Loads an explicitly selected file, or creates and loads the personal default."
  @spec from_cli(parsed :: keyword(), default_model :: String.t()) ::
          {:ok, t()} | {:error, String.t()}
  def from_cli(parsed, default_model) do
    case parsed[:config] || Options.env("LMX_CONFIG") do
      "none" -> {:ok, %__MODULE__{}}
      nil -> load_default(default_path(), default_model)
      path -> load(Path.expand(path))
    end
  end

  @doc """
  Whether these are a person's settings — read from a file, or the built-in
  defaults standing in for a default file that could not be created —
  rather than none at all, which is what `--config none` asks for.

  Both of the last two have no file and no `path/1`, and they differ in what
  `lmx` may guess: a hermetic run guesses nothing from the machine, while a
  person whose home directory is read-only still has keys in the
  environment and maybe a local Ollama, and `Lemieux.CLI.Models` uses them.
  A `nil` configuration is no settings, as everywhere in this module.
  """
  @spec personal?(config :: t() | nil) :: boolean()
  def personal?(%__MODULE__{personal: personal}), do: personal
  def personal?(nil), do: false

  @doc """
  Loads personal settings, creating a private basic file only when absent.

  A default file that cannot be created — a read-only home directory, a CI
  container — is not a reason to refuse every command. The defaults apply,
  with a warning saying the file could not be written; an explicit
  `--config PATH` that does not exist still fails, because somebody named it.
  """
  @spec load_default(path :: Path.t(), default_model :: String.t()) ::
          {:ok, t()} | {:error, String.t()}
  def load_default(path, _default_model) do
    case File.lstat(path) do
      {:error, :enoent} -> create_default(path)
      _existing_or_unreadable -> load(path)
    end
  end

  @doc "The file these settings were read from, or `nil` for `--config none`."
  @spec path(config :: t() | nil) :: Path.t() | nil
  def path(nil), do: nil
  def path(%__MODULE__{path: path}), do: path

  @doc """
  Sentences for the host to show at startup (`Lemieux.CLI.Runtime` makes
  them notices): fields that were ignored, a default file that could not be
  created, and what `warn/2` added.
  """
  @spec warnings(config :: t() | nil) :: [String.t()]
  def warnings(nil), do: []
  def warnings(%__MODULE__{warnings: warnings}), do: warnings

  @doc """
  Adds `warning` to `warnings/1`: something the host decided about these
  settings that the person should hear at startup — `Lemieux.CLI.Models`
  moving them off a remembered model, say. A `nil` configuration has no
  settings to speak for and stays `nil`.
  """
  @spec warn(config :: t() | nil, warning :: String.t()) :: t() | nil
  def warn(nil, _warning), do: nil

  def warn(%__MODULE__{warnings: warnings} = config, warning) when is_binary(warning),
    do: %{config | warnings: warnings ++ [warning]}

  defp create_default(path) do
    directory = Path.dirname(path)
    temporary = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    contents = """
    {
      "version": 1,
      "providers": {},
      "ixway": {
        "enabled": false
      }
    }
    """

    # Link a completed private file into place without replacing an existing
    # name. Concurrent starts must neither read partial JSON nor overwrite a
    # config another process (or the user) just created.
    try do
      with :ok <- create_directory(directory),
           :ok <- File.write(temporary, contents, [:exclusive]),
           :ok <- File.chmod(temporary, 0o600),
           :ok <- File.ln(temporary, path) do
        load(path)
      else
        {:error, :eexist} ->
          load(path)

        {:error, reason} ->
          {:ok,
           %__MODULE__{
             personal: true,
             warnings: [
               "Could not create #{path} (#{:file.format_error(reason)}); " <>
                 "using built-in defaults for this run."
             ]
           }}
      end
    after
      File.rm(temporary)
    end
  end

  defp create_directory(directory) do
    case File.mkdir(directory) do
      :ok -> File.chmod(directory, 0o700)
      {:error, :eexist} -> :ok
      error -> error
    end
  end

  @doc "Reads validated JSON without exposing credentials in errors."
  @spec load(path :: Path.t(), options :: keyword()) :: {:ok, t()} | {:error, String.t()}
  def load(path, options \\ []) do
    with {:ok, stat} <- File.stat(path),
         :ok <- regular_file(stat),
         {:ok, content} <- File.read(path),
         {:ok, settings} <- decode(content),
         {:ok, settings, warnings} <- without_unknown(settings),
         {settings, warnings} = without_empty_keys(settings, warnings),
         :ok <- Validation.validate(settings),
         :ok <- permissions(stat, settings) do
      {:ok, %__MODULE__{settings: settings, path: path, warnings: warnings, personal: true}}
    else
      {:error, :enoent} ->
        missing_file(options)

      {:error, reason} when is_atom(reason) ->
        {:error, "Cannot read lmx configuration file (#{reason})."}

      {:error, message} ->
        {:error, message}
    end
  end

  @doc """
  Saves `key` as `provider`'s credential in the config file at `path`.

  Written as `providers.PROVIDER.api_key`, where `Lemieux.CLI.Runtime` already
  looks for saved keys, and only after the whole resulting file has been
  checked: a key saved into a file `lmx` would then refuse to read would lock
  the person out on the next start. The file is private (0600) afterwards
  whatever it was before, because it now holds a secret. A missing file is
  created, with its directory, as `load_default/2` would.
  """
  @spec put_provider_key(path :: Path.t(), provider :: String.t(), key :: String.t()) ::
          :ok | {:error, String.t()}
  def put_provider_key(path, provider, key) when is_binary(path) do
    cond do
      not Validation.valid_provider_name?(provider) ->
        {:error, "#{inspect(provider)} is not a provider name lmx can save a key for."}

      not Validation.valid_key?(key) ->
        {:error, "That key is empty or spans several lines; nothing was saved."}

      true ->
        update(path, fn settings ->
          providers = Map.get(settings, "providers", %{})
          section = providers |> Map.get(provider, %{}) |> Map.put("api_key", String.trim(key))
          Map.put(settings, "providers", Map.put(providers, provider, section))
        end)
    end
  end

  @doc """
  Saves `model` as the model new sessions start with, in the file at `path`.

  The top-level `"model"`, which a flag and `LMX_MODEL` still override.
  """
  @spec put_model(path :: Path.t(), model :: String.t()) :: :ok | {:error, String.t()}
  def put_model(path, model) when is_binary(path) do
    if Validation.valid_model?(model),
      do: update(path, &Map.put(&1, "model", model)),
      else: {:error, "#{inspect(model)} is not a model specification (provider:model)."}
  end

  @doc """
  Saves one MCP server under `"mcp_servers"`, the person's own servers.

  Written in the shape `.mcp.json` and Claude Code use — the transport as
  `"type"` — without the `"name"`, which is the key, or the `"source"`,
  which says where a server was read from rather than what it is.
  """
  @spec put_mcp_server(path :: Path.t(), server :: map()) :: :ok | {:error, String.t()}
  def put_mcp_server(path, %{"name" => name} = server) when is_binary(path) and is_binary(name) do
    written =
      case server |> Map.drop(["name", "source"]) |> Map.pop("transport") do
        {transport, rest} when transport in ["stdio", "http"] -> Map.put(rest, "type", transport)
        {nil, rest} -> rest
        {_custom, _rest} -> Map.drop(server, ["name", "source"])
      end

    update(path, fn settings ->
      Map.update(settings, "mcp_servers", %{name => written}, &Map.put(&1, name, written))
    end)
  end

  def put_mcp_server(_path, _server), do: {:error, "An MCP server needs a name."}

  @doc """
  Rewrites the config file at `path` through `fun`, which receives and returns
  the decoded settings.

  The result is validated as `load/2` would read it, then written to a
  private temporary file beside the original and renamed over it. Fields the
  file already had and this build does not know are kept: rewriting the file
  must not delete what a newer `lmx` wrote into it.
  """
  @spec update(path :: Path.t(), fun :: (map() -> map() | {:error, String.t()})) ::
          :ok | {:error, String.t()}
  def update(path, fun) when is_binary(path) and is_function(fun, 1) do
    path = Path.expand(path)

    with {:ok, settings} <- current(path),
         %{} = updated <- fun.(settings),
         {:ok, known, _warnings} <- without_unknown(updated),
         :ok <- Validation.validate(known) do
      write_private(path, JSON.encode!(updated))
    end
  end

  defp current(path) do
    case File.read(path) do
      {:ok, content} -> decode(content)
      {:error, :enoent} -> {:ok, %{"version" => 1}}
      {:error, reason} -> {:error, "Cannot read lmx configuration file (#{reason})."}
    end
  end

  defp write_private(path, contents) do
    directory = Path.dirname(path)
    temporary = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    try do
      with :ok <- mkdir_private(directory),
           :ok <- write_new_private(temporary, contents <> "\n"),
           :ok <- File.rename(temporary, path) do
        :ok
      else
        {:error, reason} ->
          {:error, "Cannot write #{path} (#{:file.format_error(reason)})."}
      end
    after
      File.rm(temporary)
    end
  end

  # Created empty, made 0600, and only then given the contents, through the
  # descriptor that created it. Written first and made private after, the
  # file held the keys at the umask's mode (0644 under the usual 022) for a
  # moment, readable by anyone who can list a `--config` directory (found in
  # review, 2026-10). Erlang cannot create a file with a mode, so empty is
  # what that moment holds instead.
  defp write_new_private(path, contents) do
    with {:ok, device} <- File.open(path, [:write, :exclusive, :binary]) do
      written = with :ok <- File.chmod(path, 0o600), do: IO.binwrite(device, contents)
      closed = File.close(device)
      if written == :ok, do: closed, else: written
    end
  end

  defp mkdir_private(directory) do
    case File.stat(directory) do
      {:ok, %{type: :directory}} -> :ok
      {:ok, _other} -> {:error, :enotdir}
      {:error, :enoent} -> with :ok <- File.mkdir_p(directory), do: File.chmod(directory, 0o700)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The configured `"input_modalities"` as the atoms a session takes, or `nil`.

  For a model the catalog does not know — a local vision model — so tools
  may attach images and PDFs to what it is shown.
  """
  @spec input_modalities(config :: t() | nil) :: [atom()] | nil
  def input_modalities(config) do
    case get(config, "input_modalities") do
      nil -> nil
      names -> Enum.map(names, &Validation.modality!(&1))
    end
  end

  @doc "Reads one setting; nil config is the empty host configuration."
  @spec get(config :: t() | nil, key :: String.t(), default :: term()) :: term()
  def get(config, key, default \\ nil)
  def get(nil, _key, default), do: default
  def get(%__MODULE__{settings: settings}, key, default), do: Map.get(settings, key, default)

  @doc "Returns keys saved in direct-provider sections."
  @spec api_keys(config :: t() | nil) :: %{optional(String.t()) => String.t()}
  def api_keys(config) do
    for {provider, %{"api_key" => key}} <- get(config, "providers", %{}),
        provider != "codex_pooler",
        into: %{},
        do: {provider, key}
  end

  @doc "Returns API base URLs saved in direct-provider sections."
  @spec provider_base_urls(t() | nil) :: %{optional(String.t()) => String.t()}
  def provider_base_urls(config) do
    for {provider, %{"base_url" => url}} <- get(config, "providers", %{}),
        provider != "codex_pooler",
        into: %{},
        do: {provider, url}
  end

  @doc "Returns explicit overrides for context window discovery through provider model lists."
  @spec provider_context_discovery(config :: t() | nil) :: %{optional(String.t()) => boolean()}
  def provider_context_discovery(config) do
    for {provider, %{"discover_context_window" => enabled}} <- get(config, "providers", %{}),
        into: %{},
        do: {provider, enabled}
  end

  @doc "Returns the private saved key for one search provider, without enabling search."
  @spec web_search_api_key(config :: t() | nil, provider :: String.t()) :: String.t() | nil
  def web_search_api_key(config, provider) do
    config
    |> get("web_search_providers", %{})
    |> Map.get(provider, %{})
    |> Map.get("api_key")
  end

  @doc "Returns configured per-provider model choices for TUI switching."
  @spec preferred_models(config :: t() | nil) :: %{optional(String.t()) => String.t()}
  def preferred_models(config) do
    preferred =
      for {provider, %{"model" => model}} <- get(config, "providers", %{}),
          into: %{},
          do: {provider, model}

    case get(config, "ixway", %{})["model"] do
      nil -> preferred
      model -> Map.put(preferred, "ixway", model)
    end
  end

  @doc "Returns the file's direct startup model, if one is explicit or unambiguous."
  @spec direct_model(config :: t() | nil) :: String.t() | nil
  def direct_model(config) do
    get(config, "model") ||
      case config
           |> get("providers", %{})
           |> Enum.flat_map(fn
             {_provider, %{"model" => model}} -> [model]
             _other -> []
           end) do
        [model] -> model
        _otherwise -> nil
      end
  end

  @doc "Returns the saved effort for a selected model's route, if configured."
  @spec effort(config :: t() | nil, model :: String.t()) :: String.t() | nil
  def effort(config, model) do
    case ModelSpec.provider(model) do
      "ixway" ->
        get(config, "ixway", %{})["effort"]

      provider when is_binary(provider) ->
        get(config, "providers", %{}) |> Map.get(provider, %{}) |> Map.get("effort")

      nil ->
        nil
    end
  end

  @doc "Returns configured effort defaults by provider for interactive switching."
  @spec preferred_efforts(config :: t() | nil) :: %{optional(String.t()) => String.t()}
  def preferred_efforts(config) do
    efforts =
      for {provider, %{"effort" => effort}} <- get(config, "providers", %{}),
          into: %{},
          do: {provider, effort}

    case get(config, "ixway", %{})["effort"] do
      nil -> efforts
      effort -> Map.put(efforts, "ixway", effort)
    end
  end

  @doc "Resolves mutually exclusive inference routes and the new-session model."
  @spec inference(config :: t(), parsed :: keyword(), default_model :: String.t()) ::
          {:ok, keyword()} | {:error, String.t()}
  def inference(config, parsed, default_model) do
    # Blank counts as unset (`Lemieux.CLI.Options.env/1`): an empty
    # `LMX_ROUTER` was otherwise a router named "" and an empty
    # `LMX_IXWAY_URL` an Ixway route to nowhere, each refusing every command.
    env = [
      router: Options.env("LMX_ROUTER"),
      ixway: Options.env("LMX_IXWAY_URL"),
      base_url: Options.env("LMX_BASE_URL")
    ]

    ixway = get(config, "ixway", %{})

    with {:ok, flag_mode} <- mode(parsed),
         {:ok, mode} <- selected_mode(flag_mode, env, ixway),
         {:ok, route} <- route(mode, parsed, env, config, ixway) do
      model =
        parsed[:model] || Options.env("LMX_MODEL") ||
          file_model(mode, config, ixway, default_model)

      {:ok, Keyword.put(route, :model, model)}
    end
  end

  defp mode(options) do
    mode(options[:router], options[:ixway], options[:base_url])
  end

  defp mode(router, ixway, base_url) when router in [nil, "direct", "ixway"],
    do: standard_mode(router, ixway, base_url)

  # Other names select Codex Pooler or a route an extension registers.
  # Registration is checked once the extensions are
  # loaded (`Lemieux.CLI.Routes.selected/2`). Like Ixway, a route owns its
  # destination, so a URL for another cannot sit in the same layer.
  defp mode(router, ixway, base_url) do
    cond do
      not Routes.valid_name?(router) ->
        {:error,
         "--router/LMX_ROUTER must be direct, ixway or the name of a registered model route " <>
           "(lowercase letters, digits and _)."}

      not is_nil(ixway) or not is_nil(base_url) ->
        {:error,
         "A model route cannot be combined with an Ixway URL or a provider base URL in the " <>
           "same configuration layer."}

      true ->
        {:ok, router}
    end
  end

  defp standard_mode(_router, ixway, base_url) when not is_nil(ixway) and not is_nil(base_url),
    do:
      {:error,
       "Ixway cannot be combined with --base-url/LMX_BASE_URL in the same configuration layer."}

  defp standard_mode("direct", ixway, _base_url) when not is_nil(ixway),
    do:
      {:error,
       "Direct routing cannot be combined with an Ixway URL in the same configuration layer."}

  defp standard_mode("ixway", _ixway, base_url) when not is_nil(base_url),
    do:
      {:error,
       "Ixway cannot be combined with a provider base URL in the same configuration layer."}

  defp standard_mode(router, _ixway, _base_url) when is_binary(router), do: {:ok, router}
  defp standard_mode(nil, ixway, _base_url) when is_binary(ixway), do: {:ok, "ixway"}
  defp standard_mode(nil, nil, base_url) when is_binary(base_url), do: {:ok, "direct"}
  defp standard_mode(nil, nil, nil), do: {:ok, nil}

  defp selected_mode(nil, env, ixway) do
    with {:ok, env_mode} <- mode(env),
         do: {:ok, env_mode || if(ixway["enabled"] == true, do: "ixway", else: "direct")}
  end

  defp selected_mode(flag_mode, _env, _ixway), do: {:ok, flag_mode}

  defp route("ixway", parsed, env, _config, ixway) do
    endpoint = parsed[:ixway] || env[:ixway] || ixway["endpoint"]

    if Ixway.valid_endpoint?(endpoint),
      do: {:ok, [ixway: endpoint, base_url: nil, route: nil]},
      else:
        {:error,
         "Ixway requires an http(s) instance origin without /v1, credentials, query or fragment."}
  end

  defp route("direct", parsed, env, config, _ixway) do
    url = parsed[:base_url] || env[:base_url] || get(config, "base_url")

    if is_nil(url) or Validation.valid_base_url?(url),
      do: {:ok, [ixway: nil, base_url: url, route: nil]},
      else: {:error, "--base-url wants an absolute http:// or https:// URL"}
  end

  defp route(name, _parsed, _env, _config, _ixway),
    do: {:ok, [ixway: nil, base_url: nil, route: name]}

  defp file_model("ixway", config, ixway, _default),
    do: ixway["model"] || ixway_file_model(get(config, "model"))

  defp file_model("direct", config, _ixway, default), do: direct_model(config) || default

  # A selected route starts on the file's model when the file chose one of
  # that route's, else on the route's advertised default — never on the
  # file's direct model, which the route does not serve.
  defp file_model(name, config, _ixway, _default) do
    configured = get(config, "model")

    cond do
      is_binary(configured) and ModelSpec.provider(configured) == name -> configured
      model = get_in(get(config, "providers", %{}), [name, "model"]) -> model
      true -> ModelSpec.default_selection(name)
    end
  end

  # The starter's direct model must not prevent a later --ixway opt-in from
  # selecting the gateway's advertised default. Explicit flag/env models still
  # pass through validation and report a mismatched namespace.
  defp ixway_file_model("ixway:" <> _id = model), do: model
  defp ixway_file_model(_direct_or_absent), do: "ixway:@default"

  defp decode(content) do
    case JSON.decode(content) do
      {:ok, settings} when is_map(settings) -> {:ok, settings}
      _ -> {:error, "lmx configuration must be a valid JSON object."}
    end
  end

  # Unknown top-level fields become warnings, except the two kinds the module
  # documentation says must fail. What is returned has them removed, so every
  # later check reads only fields it knows.
  defp without_unknown(settings) do
    unknown = settings |> Map.keys() |> Enum.reject(&(&1 in @fields)) |> Enum.sort()

    case Enum.find_value(unknown, &refused_field/1) do
      nil ->
        warnings =
          Enum.map(unknown, fn key ->
            "Unknown field #{inspect(key)} in the lmx config#{suggestion(key, @fields)}; it is ignored."
          end)

        {:ok, Map.drop(settings, unknown), warnings}

      message ->
        {:error, message}
    end
  end

  # The module documentation's "An empty key is a placeholder": every
  # `api_key` that is an empty or blank string, wherever the file keeps one,
  # becomes a warning naming its path and leaves the settings. Only the
  # places the runtime reads a key from are looked at, and only when the
  # section around it is the object it should be; a section that is not is
  # left for `Validation.validate/1` to name.
  defp without_empty_keys(settings, warnings) do
    Enum.reduce(empty_key_paths(settings), {settings, warnings}, fn path, {settings, warnings} ->
      warning =
        "Empty field #{inspect(Enum.join(path, "."))} in the lmx config; it is ignored. " <>
          "Supply the key there, or remove the placeholder."

      {drop_path(settings, path), warnings ++ [warning]}
    end)
  end

  defp empty_key_paths(settings) do
    settings
    |> Enum.flat_map(fn
      {"ixway" = section, %{"api_key" => key}} ->
        [{[section, "api_key"], key}]

      # The Ixway entry has no key of its own, so an empty one there is not a
      # placeholder to warn about: it is refused with a pointer to where the
      # gateway key lives (`Validation.systemone_entry_fields/3`).
      {section, providers}
      when section in ~w(providers web_search_providers systemone_providers) and
             is_map(providers) ->
        for {name, fields} <- providers,
            key_name <- ["api_key", "usage_api_key"],
            is_map(fields) and Map.has_key?(fields, key_name),
            not (section == "systemone_providers" and name == "ixway"),
            do: {[section, name, key_name], fields[key_name]}

      _other ->
        []
    end)
    |> Enum.filter(fn {_path, key} -> is_binary(key) and String.trim(key) == "" end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp drop_path(settings, path) do
    {parents, [key]} = Enum.split(path, -1)
    update_in(settings, parents, &Map.delete(&1, key))
  end

  defp refused_field(key) do
    case Map.fetch(@retired_fields, key) do
      {:ok, moved} ->
        "Unknown field #{inspect(key)} in the lmx config: #{moved}."

      :error ->
        case Validation.closest(key, @fields) do
          routing when routing in @routing_fields ->
            "Unknown field #{inspect(key)} in the lmx config (did you mean #{inspect(routing)}?). " <>
              "It is refused rather than ignored because it could change where requests go."

          _other ->
            nil
        end
    end
  end

  @doc false
  @spec suggestion(key :: String.t(), known :: [String.t()]) :: String.t()
  defdelegate suggestion(key, known), to: Validation

  defp permissions(stat, settings) do
    secrets? =
      section_has_keys?(settings, "providers") or
        section_has_keys?(settings, "web_search_providers") or
        section_has_keys?(settings, "systemone_providers") or
        get_in(settings, ["ixway", "api_key"]) != nil

    check_mode(:os.type(), stat.mode, secrets?)
  end

  @doc false
  # Windows has no POSIX modes: Erlang reports every writable file there as
  # 0666, so this check refused every configuration on Windows, the default
  # one lmx had just created included (found in the launch review, 2026-10).
  # There the profile directory's ACLs are what keep the file private.
  @spec check_mode(os :: {atom(), atom()}, mode :: non_neg_integer(), secrets? :: boolean()) ::
          :ok | {:error, String.t()}
  def check_mode({:win32, _name}, _mode, _secrets?), do: :ok

  def check_mode(_unix, mode, secrets?) do
    mask = if secrets?, do: 0o077, else: 0o022

    if Bitwise.band(mode, mask) == 0,
      do: :ok,
      else:
        {:error, "lmx config permissions are too open. Run chmod 600 on the configuration file."}
  end

  defp section_has_keys?(settings, section) do
    Enum.any?(Map.get(settings, section, %{}), fn {_name, fields} ->
      Map.has_key?(fields, "api_key") or Map.has_key?(fields, "usage_api_key")
    end)
  end

  defp regular_file(%{type: :regular}), do: :ok
  defp regular_file(_stat), do: {:error, "lmx configuration must be a regular file."}

  defp missing_file(options) do
    if Keyword.get(options, :optional, false),
      do: {:ok, %__MODULE__{}},
      else: {:error, "The selected lmx configuration file does not exist."}
  end
end
