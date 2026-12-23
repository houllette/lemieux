defmodule Lemieux.Session.Catalog do
  @moduledoc false

  alias Lemieux.MCP
  alias Lemieux.MCP.RemoteTool
  alias Lemieux.ModelSpec
  alias Lemieux.Provider
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Provider.Priority
  alias Lemieux.Session.Compacting
  alias Lemieux.Session.Core
  alias Lemieux.Session.Setup
  alias Lemieux.Session.State
  alias Lemieux.Session.Window
  alias Lemieux.Tool
  alias Lemieux.Tool.Descriptor
  alias Lemieux.Tool.Profile

  @doc "Lists local tool names allowed by the session's profile."
  @spec local_tool_names(state :: State.t()) :: [String.t()]
  def local_tool_names(state) do
    state.tool_profile
    |> Profile.filter(state.local_tools)
    |> Enum.map(&Tool.name/1)
  end

  @doc "Combines the local tools with available remote tools."
  @spec tool_catalog(state :: State.t()) :: [Tool.t()]
  def tool_catalog(state), do: state.local_tools ++ remote_tools(state)

  # Every enabled server's tools, with names settled across servers by
  # `Lemieux.MCP.disambiguate/1`: two servers offering a tool that sanitises to
  # the same name must not reach a provider as one name for two tools.
  @doc "Excludes tools belonging to MCP servers that currently have errors."
  @spec remote_tools(state :: State.t()) :: [Tool.t()]
  def remote_tools(state),
    do: Enum.reject(discovered_remote_tools(state), &Map.has_key?(state.mcp_errors, &1.server))

  # Keep cached descriptors for inspection after a transport closes. Names are
  # settled before filtering unavailable servers so unrelated names stay stable.
  @doc "Collects the tools discovered on the configured MCP servers."
  @spec discovered_remote_tools(state :: State.t()) :: [Tool.t()]
  def discovered_remote_tools(state) do
    state.mcp_servers
    |> Enum.flat_map(fn config ->
      {tools, _clients} = Map.get(state.mcp_connections, config["name"], {[], []})
      if MapSet.member?(state.mcp_disabled, config["name"]), do: [], else: tools
    end)
    |> MCP.disambiguate()
  end

  @doc "Reports each tool's source, access state and deferred visibility."
  @spec tool_statuses(state :: State.t()) :: [map()]
  def tool_statuses(state) do
    deferred = Tool.Exposure.pending(state.hooks, state.request_count, state.explicit_tools)

    Enum.map(tool_catalog(state), fn tool ->
      allowed? = Profile.allowed?(state.tool_profile, tool)

      %{
        name: Tool.name(tool),
        description: Tool.description(tool),
        source: tool_source(tool),
        allowed?: allowed?,
        enabled?: allowed? and not MapSet.member?(state.disabled_tools, Tool.name(tool))
      }
      |> deferred_status(deferred)
    end)
  end

  defp deferred_status(%{name: name, enabled?: true} = status, deferred)
       when is_map_key(deferred, name),
       do: Map.put(status, :deferred_until, Map.fetch!(deferred, name))

  defp deferred_status(status, _deferred), do: status

  # Paired with the name, because `{:tools_disallowed, _}` is the only thing a
  # host or a person ever sees about a refusal and "not authorized" on its own
  # sends them looking at the wrong setting.
  @doc "Pairs each tool refused by the host profile with its reason."
  @spec tool_denials(profile :: Profile.t(), tools :: [Tool.t()]) :: [
          {String.t(), Profile.denial()}
        ]
  def tool_denials(profile, tools) do
    for tool <- tools,
        {:deny, reason} <- [Profile.decision(profile, tool)],
        do: {Tool.name(tool), reason}
  end

  defp tool_source(%RemoteTool{server: server}), do: {:mcp, server}
  defp tool_source(%Descriptor{executor: %RemoteTool{server: server}}), do: {:mcp, server}
  defp tool_source(_tool), do: :local

  @doc "Filters the tool catalog by host profile and session choices."
  @spec enabled_tools(tools :: [Tool.t()], disabled :: MapSet.t(), profile :: Profile.t()) :: [
          Tool.t()
        ]
  def enabled_tools(tools, disabled, profile) do
    profile
    |> Profile.filter(tools)
    |> Enum.reject(&MapSet.member?(disabled, Tool.name(&1)))
  end

  @doc "Adds or removes tool names from the disabled set."
  @spec update_disabled_tools(
          disabled :: MapSet.t(),
          names :: [String.t()],
          enabled? :: boolean()
        ) :: MapSet.t()
  def update_disabled_tools(disabled, names, true),
    do: MapSet.difference(disabled, MapSet.new(names))

  def update_disabled_tools(disabled, names, false),
    do: MapSet.union(disabled, MapSet.new(names))

  @doc "Checks and records the requested tool access change before replying."
  @spec change_tool_access(
          state :: State.t(),
          catalog :: [Tool.t()],
          names :: [String.t()],
          disabled_tools :: MapSet.t(),
          enabled? :: boolean()
        ) :: {:reply, {:ok, [String.t()]} | {:error, term()}, State.t()}
  def change_tool_access(state, _catalog, names, disabled_tools, enabled?)
      when disabled_tools == state.disabled_tools do
    action = if enabled?, do: :enabled, else: :disabled

    state =
      state
      |> record_choice(names, enabled?)
      |> Core.emit({:tool_access_changed, action, names, local_tool_names(state)})

    {:reply, {:ok, names}, state}
  end

  def change_tool_access(state, catalog, names, disabled_tools, enabled?) do
    tools = enabled_tools(catalog, disabled_tools, state.tool_profile)

    with :ok <- Tool.validate_all(tools),
         :ok <- Provider.validate_model(state.provider, state.model, tools) do
      action = if enabled?, do: :enabled, else: :disabled

      state =
        state
        |> record_choice(names, enabled?)
        |> Map.put(:disabled_tools, disabled_tools)
        |> Map.put(:tools, tools)
        |> Setup.record_config()
        |> Core.append(Setup.tool_profile_notice(state, tools))
        |> Core.emit({:tool_access_changed, action, names, local_tool_names(state)})

      {:reply, {:ok, names}, state}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp record_choice(state, names, enabled?) do
    explicit = update_disabled_tools(state.explicit_tools, names, not enabled?)
    %{state | explicit_tools: explicit}
  end

  # A child's result envelope is the durable record of what it was billed, so the
  # parent's accounting only becomes true when one lands — before this, a
  # cancelled child's tokens were on the transcript and on nobody's screen. Only
  # `:subagent_result`: the `:subagent_group_result` that follows repeats the same
  # usage, and `Lemieux.Context.delegated_usages/1` says why folding both would
  # count a fan-out twice.
  @doc "Publishes a fresh context position when delegated usage settles."
  @spec delegated_settled(state :: State.t(), type :: atom()) :: State.t()
  def delegated_settled(state, :subagent_result),
    do: Core.emit(state, {:context, Compacting.context(state)})

  def delegated_settled(state, _type), do: state

  @doc "Validates the target model and retains only compatible request settings."
  @spec change_model(state :: State.t(), model :: String.t()) ::
          {:reply, {:ok, String.t()} | {:error, term()}, State.t()}
  def change_model(state, model) do
    params =
      if state.params[:standard_access] == true and
           not Provider.standard_access?(state.provider, model),
         do: Keyword.delete(state.params, :standard_access),
         else: state.params

    change_model(state, model, params)
  end

  @doc "Selects standard access even when the model name stays the same."
  @spec select_standard_model(state :: State.t(), model :: String.t()) ::
          {:reply, {:ok, String.t()} | {:error, term()}, State.t()}
  def select_standard_model(%{model: model} = state, model) do
    state = %{state | params: Keyword.put(state.params, :standard_access, true)}
    {:reply, {:ok, model}, Setup.record_config(state)}
  end

  def select_standard_model(state, model),
    do: change_model(state, model, Keyword.put(state.params, :standard_access, true))

  defp change_model(state, model, params) do
    case Provider.validate_model(state.provider, model, state.tools) do
      :ok ->
        previous = state.model
        previous_effort = reasoning_effort(state)
        previous_params = state.params

        params =
          %{state | params: params}
          |> compatible_reasoning_params(model)
          |> compatible_priority_params(state.provider, model)

        state =
          state
          |> Map.put(:model, model)
          |> Map.put(:params, params)
          |> Core.forget_compaction_failures()
          |> Setup.record_config()
          |> Core.emit({:model_changed, previous, model})

        state = maybe_emit_effort_change(state, previous_effort, reasoning_effort(state))
        state = emit_priority_changes(state, previous_params)

        {:reply, {:ok, model}, Window.refresh(state)}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  # A refusal that states the window is the most authoritative statement of it a
  # session ever gets — for a model newer than the catalog, the only one. It
  # replaces what the provider said or the fallback stood in for, never what a
  # host configured, and a model change asks the provider again.
  @doc "Learns a provider-reported window without overriding a configured value."
  @spec learn_window(state :: State.t(), reason :: term()) :: State.t()
  def learn_window(%{context_window_source: :configured} = state, _reason), do: state

  def learn_window(state, reason) do
    case ProviderError.stated_context_window(reason) do
      window when is_integer(window) and window > 0 ->
        %{state | context_window: window, context_window_source: :stated}

      _unstated ->
        state
    end
  end

  @doc "Lists models compatible with the current session requirements."
  @spec models(state :: State.t()) :: [String.t()]
  def models(state) do
    requirements =
      if state.tools == [], do: [chat: true], else: [chat: true, tools: true]

    current =
      case Provider.validate_model(state.provider, state.model, state.tools) do
        :ok -> [state.model]
        {:error, _reason} -> []
      end

    discovered = Provider.available_models(state.provider, require: requirements)
    Enum.uniq(current ++ discovered)
  end

  # Compare against the current model and apply the choice in one call. A
  # picker may already have the compatible list. It is a hint only: the
  # selected model still goes through change_model/2 and its validation.
  @doc "Selects the preferred model when offered, falling back to the provider's first choice."
  @spec select_provider(
          state :: State.t(),
          provider :: String.t(),
          preferred :: String.t() | nil,
          offered :: [String.t()] | nil
        ) :: {:reply, {:ok, String.t()} | {:error, term()}, State.t()}
  def select_provider(state, provider, preferred, offered) do
    case offered || models_for(state, provider) do
      [first | _rest] = models ->
        model = if preferred in models, do: preferred, else: first
        change_model(state, model)

      [] ->
        {:reply, {:error, {:provider_unavailable, provider}}, state}
    end
  end

  @doc "Returns the effort, speed and priority choices for the current model."
  @spec model_options(state :: State.t()) :: map()
  def model_options(state) do
    %{
      reasoning_efforts: Provider.reasoning_efforts(state.provider, state.model),
      fast_modes: Provider.fast_modes(state.provider, state.model),
      priority_tiers: Provider.priority_tiers(state.provider, state.model)
    }
  end

  @doc "Filters available models to the named provider."
  @spec models_for(state :: State.t(), provider :: String.t()) :: [String.t()]
  def models_for(state, provider) do
    provider = provider |> String.trim() |> String.downcase()
    Enum.filter(models(state), &(ModelSpec.provider(&1) == provider))
  end

  @doc "Validates and records a fast mode selection for the current model."
  @spec change_fast_mode(state :: State.t(), mode :: String.t()) ::
          {:reply, {:ok, String.t()} | {:error, term()}, State.t()}
  def change_fast_mode(state, mode) do
    current = Priority.fast_mode(state.params)
    mode = mode |> String.trim() |> String.downcase() |> fast_choice(current)
    supported = Provider.fast_modes(state.provider, state.model)

    cond do
      mode not in ["off" | supported] ->
        {:reply, {:error, {:fast_mode_unsupported, state.model, mode, supported}}, state}

      mode == current and not Keyword.has_key?(state.params, :priority) ->
        {:reply, {:ok, mode}, state}

      true ->
        put_priority(state, :fast_mode, mode)
    end
  end

  @doc "Applies a supported priority tier or reports the available choices."
  @spec change_priority(state :: State.t(), requested :: String.t()) ::
          {:reply, {:ok, String.t()} | {:error, term()}, State.t()}
  def change_priority(state, requested) do
    tier = requested |> String.trim() |> String.downcase()
    choices = Provider.priority_tiers(state.provider, state.model)

    if List.keymember?(choices, tier, 0),
      do: put_priority(state, :priority, tier),
      else:
        {:reply,
         {:error, {:priority_unsupported, state.model, tier, Enum.map(choices, &elem(&1, 0))}},
         state}
  end

  defp put_priority(state, key, tier) do
    previous = state.params
    params = previous |> Priority.clear() |> Keyword.put(key, tier)

    state =
      if Priority.explicit(previous) == Priority.explicit(params) do
        state
      else
        state
        |> Map.put(:params, params)
        |> Setup.record_config()
        |> emit_priority_changes(previous)
      end

    {:reply, {:ok, tier}, state}
  end

  defp emit_priority_changes(state, previous) do
    state
    |> emit_setting_change(
      :fast_mode_changed,
      Priority.fast_mode(previous),
      Priority.fast_mode(state.params)
    )
    |> emit_setting_change(
      :priority_changed,
      Priority.requested(previous),
      Priority.requested(state.params)
    )
  end

  defp emit_setting_change(state, _kind, value, value), do: state
  defp emit_setting_change(state, kind, old, new), do: Core.emit(state, {kind, old, new})

  defp fast_choice("on", _current), do: "fast"
  defp fast_choice("toggle", "off"), do: "fast"
  defp fast_choice("toggle", _current), do: "off"
  defp fast_choice(mode, _current), do: mode

  @doc "Clears a priority setting that the selected provider and model cannot use."
  @spec compatible_priority_params(
          params :: keyword(),
          provider :: Provider.t(),
          model :: String.t()
        ) :: keyword()
  def compatible_priority_params(params, provider, model) do
    supported? =
      case Keyword.fetch(params, :priority) do
        {:ok, tier} ->
          List.keymember?(Provider.priority_tiers(provider, model), tier, 0)

        :error ->
          mode = Keyword.get(params, :fast_mode, "off")
          mode == "off" or mode in Provider.fast_modes(provider, model)
      end

    if supported?, do: params, else: Priority.clear(params)
  end

  @doc "Returns the explicit reasoning effort or nil for the provider default."
  @spec reasoning_effort(state :: State.t()) :: String.t() | nil
  def reasoning_effort(state), do: normalize_effort(Keyword.get(state.params, :reasoning_effort))

  @doc "Normalizes effort names and treats the default as an absent setting."
  @spec normalize_effort(effort :: atom() | String.t()) :: String.t() | nil
  def normalize_effort(nil), do: nil
  def normalize_effort(:default), do: nil
  def normalize_effort("default"), do: nil

  def normalize_effort(effort) when is_atom(effort),
    do: effort |> Atom.to_string() |> normalize_effort()

  def normalize_effort(effort) when is_binary(effort) do
    case effort |> String.trim() |> String.downcase() do
      "" -> nil
      "default" -> nil
      normalized -> normalized
    end
  end

  @doc "Sets the effort request parameter or removes it to restore the default."
  @spec put_reasoning_effort(params :: keyword(), effort :: String.t() | nil) :: keyword()
  def put_reasoning_effort(params, nil), do: Keyword.delete(params, :reasoning_effort)

  def put_reasoning_effort(params, effort),
    do: Keyword.put(params, :reasoning_effort, effort)

  @doc "Records and announces a changed reasoning effort."
  @spec change_reasoning_effort(state :: State.t(), effort :: String.t() | nil) ::
          {:reply, {:ok, String.t()}, State.t()}
  def change_reasoning_effort(state, effort) do
    previous = reasoning_effort(state)

    if previous == effort do
      {:reply, {:ok, effort || "default"}, state}
    else
      state =
        state
        |> Map.update!(:params, &put_reasoning_effort(&1, effort))
        |> Setup.record_config()
        |> Core.emit({:reasoning_effort_changed, previous || "default", effort || "default"})

      {:reply, {:ok, effort || "default"}, state}
    end
  end

  defp compatible_reasoning_params(state, model) do
    case reasoning_effort(state) do
      nil ->
        state.params

      effort ->
        if effort in Provider.reasoning_efforts(state.provider, model),
          do: state.params,
          else: put_reasoning_effort(state.params, nil)
    end
  end

  defp maybe_emit_effort_change(state, effort, effort), do: state

  defp maybe_emit_effort_change(state, previous, current),
    do: Core.emit(state, {:reasoning_effort_changed, previous || "default", current || "default"})
end
