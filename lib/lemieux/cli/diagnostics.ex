defmodule Lemieux.CLI.Diagnostics do
  @moduledoc false
  alias Lemieux.CLI.Compatibility
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Extensions
  alias Lemieux.CLI.Logs
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.ProviderAccess
  alias Lemieux.CLI.ProviderMux
  alias Lemieux.CLI.SystemOneCompaction
  alias Lemieux.CLI.SystemOneInference
  alias Lemieux.Extensions.Permissions
  alias Lemieux.Extensions.Workspace.Discovery
  alias Lemieux.ModelSpec
  alias Lemieux.Providers.ReqLLM, as: ReqLLMProvider
  alias Lemieux.Subagent.Delegate
  alias Lemieux.Tool.Exposure
  alias Lemieux.Tool.Profile

  @doc "Summarizes the prepared session and its host settings for diagnostics."
  @spec report(options :: Lemieux.CLI.Options.t(), prepared :: map()) :: map()
  def report(options, prepared) do
    %{
      "versions" => Extensions.versions(),
      "model" => prepared.model,
      "prompt_caching" => Options.prompt_caching(options),
      "model_source" => Atom.to_string(options.host.model_source),
      "route" => route(options, prepared),
      "credentials" => credentials(options, prepared),
      "provider_access" =>
        ProviderAccess.report(
          prepared.model,
          credentials(options, prepared),
          route(options, prepared),
          effective_limits(prepared.harness)
        ),
      "compatibility" => Compatibility.report(prepared.harness.workspace),
      "systemone_provider" => Config.get(options.config, "systemone_provider"),
      "systemone_compaction" => systemone_compaction(options.config, prepared.harness),
      "systemone_inference" => systemone_inference(options.config, prepared.harness),
      "agent_memory" => agent_memory(prepared.harness),
      "repository_scout" => repository_scout(prepared.harness),
      "configuration" => configuration(options),
      "tui_module_available" => Code.ensure_loaded?(ExRatatui),
      "mcp" => mcp(options, prepared),
      "state_dir" => options.host.state_dir,
      # Where this lmx's log lines go (`Lemieux.CLI.Logs`), so the place to
      # look after a sentence that was not enough is in the report people
      # are told to attach.
      "log_file" => Logs.file(),
      "permissions" => permissions(Map.get(prepared, :permissions)),
      "sandbox" => Map.get(prepared, :sandbox),
      "checkpoints" => Map.get(prepared, :checkpoints),
      "subprocess_credentials" => subprocess_credentials(prepared.harness.environment),
      "notices" => prepared.harness.notices,
      "terminal" => terminal()
    }
  end

  # Report only the installed stock role. A host can replace the tool, and
  # the provider and policy options on a delegate are private.
  defp repository_scout(harness) do
    Enum.find_value(harness.tools || [], %{"enabled" => false}, fn
      %Delegate{name: "subagents", definitions: %{"repository-scout" => scout}} = tool ->
        if routing = tool.options[:routing] do
          pending = Exposure.pending(harness.hooks || [], 0, MapSet.new())

          %{
            "enabled" =>
              tool.name not in (harness.disabled_tools || []) and
                Profile.allowed?(Profile.new(harness.tool_profile), tool),
            "model" => scout.model,
            "model_source" => scout.metadata["model_source"],
            "scout_light_model" => routing.light_model,
            "expose_after_requests" => Map.get(pending, tool.name, 0)
          }
        end

      _other ->
        nil
    end)
  end

  @inference Lemieux.Extensions.SystemOne.Inference
  @discovery ~w(discovery wide_discovery)

  defp systemone_inference(config, harness) do
    settings = SystemOneInference.settings(config)
    configured = Map.get(settings, "mode", "auto")
    entry = Enum.find(harness.applied, &(&1["module"] == inspect(@inference)))

    if entry do
      inference_status(entry, harness, settings) |> Map.put("configured_mode", configured)
    else
      reason =
        cond do
          "systemone_inference" in Config.get(config, "disabled_extensions", []) -> "disabled"
          configured == "off" -> "off"
          true -> "restricted_recipe"
        end

      %{
        "configured_mode" => configured,
        "mode" => "off",
        "features" => [],
        "effective_features" => [],
        "active" => false,
        "may_contact_provider" => false,
        "reason" => reason
      }
    end
  end

  defp inference_status(entry, harness, settings) do
    options =
      Map.take(
        entry["options"],
        ~w(mode features provider max_evaluations timeout_ms max_cost_usd reservation_per_call_usd)
      )

    selector = discovery_selector(harness)

    owner =
      case selector do
        "host" -> "host"
        "off" -> nil
        _ -> "systemone_inference"
      end

    features = options["features"]
    effective = if owner == "systemone_inference", do: features, else: features -- @discovery
    active = entry["active"] and effective != []
    external = active and not is_nil(options["provider"]) and effective != ["log_runs"]

    Map.merge(options, %{
      "discovery_selector" => selector,
      "discovery_owner" => owner,
      "active" => active,
      "effective_features" => effective,
      "may_contact_provider" => external,
      "reason" => inference_reason(options, settings, effective, owner)
    })
  end

  defp inference_reason(options, settings, effective, owner) do
    cond do
      effective == [] and owner == "host" ->
        "host_selector"

      effective == [] ->
        "no_discovery"

      options["mode"] == "auto" and settings["provider"] != nil and is_nil(options["provider"]) ->
        "provider_unavailable"

      effective -- @discovery == [] ->
        "when_schemas_hidden"

      true ->
        "request_dependent"
    end
  end

  defp discovery_selector(harness) do
    Enum.find_value(harness.applied, "off", fn
      %{"module" => "Lemieux.Extensions.MCPDiscovery", "active" => true, "options" => opts} ->
        selector_owner(opts, Keyword.get(harness.hooks || [], :recommend_tools))

      _ ->
        nil
    end)
  end

  defp selector_owner(%{"selector" => "host"}, _), do: "host"
  defp selector_owner(_, nil), do: "off"

  defp selector_owner(opts, hook) do
    if Function.info(hook, :module) == {:module, @inference}, do: opts["mode"], else: "host"
  end

  defp agent_memory(harness) do
    memory =
      Enum.find_value(harness.applied, fn
        %{"module" => "Lemieux.Extensions.AgentMemory", "options" => opts} -> opts
        %{"module" => "Lemieux.Extensions.Continuity", "options" => opts} -> opts["agent_memory"]
        _ -> nil
      end)

    case memory do
      nil ->
        %{"mode" => "off", "recall_keys" => []}

      options ->
        Map.take(
          options,
          ~w(mode recall_keys required access max_bytes timeout_ms automatic_recall embedder)
        )
    end
  end

  defp effective_limits(harness) do
    %{
      "max_requests" => harness.max_requests,
      "max_cost_usd" => harness.max_cost_usd,
      "job_limits" =>
        Map.new(harness.job_limits || [], fn {key, value} -> {Atom.to_string(key), value} end)
    }
  end

  # What decides colour on the screen, for a report about a screen that
  # opened without any: an inherited `NO_COLOR` looks exactly like a terminal
  # that cannot draw colour (issue #4). `NO_COLOR` is reported by presence,
  # since any non-empty value means the same; `TERM` and `COLORTERM` are
  # reported as they are, because their values are what a reader needs.
  defp terminal do
    %{
      "term" => System.get_env("TERM"),
      "colorterm" => System.get_env("COLORTERM"),
      "no_color" => if(System.get_env("NO_COLOR") in [nil, ""], do: "unset", else: "set")
    }
  end

  # The file the servers came from — the named one, or the repository's own —
  # and whether the repository's are still waiting for somebody to trust them.
  defp mcp(options, prepared) do
    cwd = Keyword.get_lazy(prepared.options, :cwd, &File.cwd!/0)

    project =
      if is_nil(options.mcp_config),
        do: Discovery.project_mcp_config(cwd)

    report = %{"file" => options.mcp_config || project, "servers" => servers(prepared.harness)}

    case Map.get(prepared, :mcp_trust) do
      %{status: status, servers: held} ->
        Map.merge(report, %{
          "trust" => Atom.to_string(status),
          "held" => Enum.map(held, & &1["name"])
        })

      nil ->
        report
    end
  end

  defp permissions(nil), do: %{"mode" => "off"}

  defp permissions(handle) do
    mode = Permissions.mode(handle)
    %{"mode" => Atom.to_string(mode), "store" => handle.store}
  end

  # Names, never values: which variables commands are allowed to keep.
  defp subprocess_credentials(environment) do
    case Lemieux.Environment.credentials(environment) do
      :inherit -> %{"scrubbed" => false}
      {:scrub, allow} -> %{"scrubbed" => true, "allow" => allow}
    end
  end

  defp servers(harness), do: Enum.map(harness.mcp_servers || [], & &1["name"])
  # The route the start model is on: Ixway, a `--router NAME` route, or one
  # the model's own name selects among the registered ones; else the gateway
  # a base URL points at, else direct.
  defp route(%{ixway: endpoint}, _prepared) when is_binary(endpoint), do: "ixway"
  defp route(%{host: %{route: name}}, _prepared) when is_binary(name), do: name

  defp route(options, %{model: model} = prepared) do
    name = ModelSpec.provider(model)
    url = options.base_url || Config.provider_base_urls(options.config)[name]

    cond do
      name in Map.get(prepared, :routes, []) -> name
      is_binary(url) -> "provider_compatible_gateway"
      true -> "direct"
    end
  end

  # Only names and presence are returned. URLs, configuration values, headers
  # and key lookup errors may contain secrets and do not belong in diagnostics.
  #
  # Read as `Lemieux.CLI.Options` and `Lemieux.CLI.Limits` read them
  # (`Options.env/1`), so a blank variable is the unset one they treat it
  # as. Read with `System.get_env/1`, a blank `LMX_MAX_TURNS` was listed as
  # set although no limit came from it, and a blank `LMX_CONFIG` was
  # reported as the file `""`.
  @environment ~w(LMX_MODEL LMX_ROUTER LMX_BASE_URL LMX_IXWAY_URL
                  LMX_MAX_TURNS LMX_MAX_REQUESTS LMX_MAX_COST_USD
                  LMX_MAX_TOTAL_REQUESTS LMX_MAX_TOTAL_COST_USD)

  # Report the provider the host actually installed. Resolving it again
  # would report a destination even in a host without the bundled step.
  defp systemone_compaction(config, harness) do
    mode = SystemOneCompaction.mode(config)

    provider =
      Enum.find_value(harness.applied, fn
        %{"module" => "LemieuxSystemOneCompaction", "active" => true, "options" => opts} ->
          opts["provider"]

        _ ->
          nil
      end)

    %{"mode" => mode, "provider" => provider}
  end

  defp configuration(options) do
    %{
      "file" => options.given[:config] || Options.env("LMX_CONFIG") || Config.default_path(),
      "flags" => options.given |> Keyword.keys() |> Enum.map(&to_string/1) |> Enum.uniq(),
      "environment" => Enum.filter(@environment, &Options.env/1),
      "file_fields" => Map.keys((options.config && options.config.settings) || %{}) |> Enum.sort()
    }
  end

  defp credentials(%{ixway: endpoint} = options, _prepared) when is_binary(endpoint) do
    key = System.get_env("IXWAY_API_KEY") || Config.get(options.config, "ixway", %{})["api_key"]
    %{"status" => presence(key), "environment_variable" => "IXWAY_API_KEY"}
  end

  # The connection the model's requests go to: a registered route keeps its
  # own credential (`Lemieux.Provider.Route`), and only names are reported.
  defp credentials(options, %{options: runtime, model: model}) do
    case runtime |> Keyword.fetch!(:provider) |> connection(model) do
      {Lemieux.Providers.ReqLLM, _state} = provider ->
        case ReqLLMProvider.route(provider) do
          nil ->
            provider_credentials(options, ModelSpec.provider(model))

          {module, _state} ->
            %{
              "status" => "route_managed",
              "route" => ModelSpec.provider(model),
              "module" => inspect(module)
            }
        end

      _host_provider ->
        %{"status" => "host_managed"}
    end
  end

  defp connection({ProviderMux, _state} = provider, model), do: ProviderMux.child(provider, model)
  defp connection(provider, _model), do: provider

  defp provider_credentials(_options, "mtplx"), do: %{"status" => "not_required"}

  defp provider_credentials(options, "baseten"),
    do: bearer_credentials(options, "baseten", :baseten)

  defp provider_credentials(options, name) do
    # Transport aliases use the same credential identity as the provider path.
    credential_name = if name == "ollama_cloud", do: "ollama", else: name

    case Enum.find(ReqLLM.Providers.list(), &(Atom.to_string(&1) == credential_name)) do
      nil -> %{"status" => "unknown_provider"}
      provider -> known_provider_credentials(options, name, provider)
    end
  end

  defp known_provider_credentials(options, name, provider) do
    {:ok, module} = ReqLLM.provider(provider)

    if function_exported?(module, :default_env_key, 0) or name == "ollama_cloud" do
      bearer_credentials(options, name, provider)
    else
      %{"status" => "not_required"}
    end
  end

  defp bearer_credentials(options, name, provider) do
    env = ReqLLM.Keys.env_var_name(provider)
    configured = Application.get_env(:req_llm, ReqLLM.Keys.config_key(provider))
    saved = Config.api_keys(options.config)[name]
    env_key = System.get_env(env)

    {key, source} =
      cond do
        is_nil(configured) and name == "vllm" and is_binary(saved) -> {saved, "personal_config"}
        is_nil(configured || env_key) -> {saved, "personal_config"}
        true -> {configured || env_key, "environment_or_application"}
      end

    %{"status" => presence(key), "environment_variable" => env, "source" => source}
  end

  defp presence(value) when is_binary(value) and value != "", do: "present_not_verified"
  defp presence(_value), do: "missing"
end
