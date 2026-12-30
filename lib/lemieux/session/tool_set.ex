defmodule Lemieux.Session.ToolSet do
  @moduledoc false

  alias Lemieux.Contribution.Runtime
  alias Lemieux.Provider
  alias Lemieux.Session.{Boot, Catalog, Core, Setup, State}
  alias Lemieux.Tool

  # A full profile switch resets local toggles and discards the old recipe.
  # A temporary change may retain named toggles across both directions.
  # Editing one extension instead starts from the equipped tools, preserves
  # unrelated choices and supplies updated, inert assembly notes. The host
  # builds the replacement outside the session. Only an idle session with
  # the same equipment can commit it.
  @doc "Reads the configured catalog and its provenance for a trusted host."
  @spec read(session :: pid()) :: map()
  def read(session), do: GenServer.call(session, :tool_equipment)

  @doc "Commits a prepared catalog change if the host's original read still matches."
  @spec commit(session :: pid(), previous :: map(), change :: map()) ::
          {:ok, [String.t()]} | {:error, term()}
  def commit(session, previous, change),
    do: GenServer.call(session, {:refresh_tools, previous, change}, :infinity)

  @doc """
  Prepares the inverse of a temporary profile change for a live host.
  The restricted profile drops its recipe. Only an exact reversal can
  restore it, using the same catalog check as any other equipment change.
  """
  @spec profile_return(previous :: map(), change :: map()) :: {map(), map()}
  def profile_return(previous, change) do
    {assembly, context} = Map.pop(previous.context, "assembly")
    expected = %{previous | tools: change.tools, context: context}
    restore = %{tools: previous.tools, retain: change.retain, assembly: assembly}
    {expected, restore}
  end

  @doc false
  @spec snapshot(state :: State.t()) :: map()
  def snapshot(state) do
    %{
      tools: state.configured_tools,
      context: state.evidence.harness_context,
      max_requests: state.max_requests,
      system: state.system
    }
  end

  @doc false
  @spec replace(state :: State.t(), tools :: [Tool.t()]) :: tuple()
  def replace(state, tools), do: install(state, tools, %{retain: []})

  @doc false
  @spec refresh(state :: State.t(), previous :: map(), change :: map()) :: tuple()
  def refresh(state, previous, change) do
    if previous === snapshot(state),
      do: install(state, change.tools, change),
      else: {:reply, {:error, :stale_catalog}, state}
  end

  defp disabled_tools(state, tools, %{retain: retain}) do
    names = MapSet.new(state.local_tools ++ tools, &Tool.name/1)
    reset = MapSet.difference(names, MapSet.new(retain))
    MapSet.difference(state.disabled_tools, reset)
  end

  defp disabled_tools(state, _tools, _change), do: state.disabled_tools

  defp install(state, configured, change) do
    local = configured ++ state.host_tools

    with false <- Core.busy?(state),
         :ok <- Tool.validate_all(local),
         [] <- Catalog.tool_denials(state.tool_profile, local),
         disabled = disabled_tools(state, local, change),
         tools =
           Catalog.enabled_tools(
             local ++ Catalog.remote_tools(state),
             disabled,
             state.tool_profile
           ),
         :ok <- Tool.validate_all(tools),
         :ok <- Provider.validate_model(state.provider, state.model, tools),
         {:ok, updated} <- equipment(state, change) do
      previous = Catalog.local_tool_names(state)
      names = Enum.map(configured, &Tool.name/1)

      updated =
        %{
          updated
          | configured_tools: configured,
            local_tools: local,
            disabled_tools: disabled,
            tools: tools
        }
        |> Setup.record_config()
        |> Core.append(Setup.tool_profile_notice(state, tools))
        |> Core.emit({:tools_changed, previous, names})

      {:reply, {:ok, Enum.map(local, &Tool.name/1)}, updated}
    else
      true -> {:reply, {:error, :busy}, state}
      denials when is_list(denials) -> {:reply, {:error, {:tools_disallowed, denials}}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp equipment(state, %{retain: _, assembly: assembly}) when is_map(assembly) do
    context = Map.put(state.evidence.harness_context, "assembly", assembly)
    {:ok, Core.put_evidence(state, :harness_context, context)}
  end

  defp equipment(state, %{retain: _}), do: {:ok, Core.forget_assembly(state)}

  defp equipment(state, change) do
    # Keep independent hooks, including ones reloaded while the host was
    # preparing the edit. Never reset a budget or widen an existing limit.
    hooks =
      Enum.reject(state.hooks, fn
        {kind, fun} when kind in [:prepare_next_turn, :stop] and is_function(fun) ->
          {:module, module} = :erlang.fun_info(fun, :module)
          module in change.modules

        _other ->
          false
      end)

    with {:ok, runtime} <-
           Runtime.replace_status(
             state.contribution_runtime,
             change.status,
             Boot.contribution_context(state)
           ) do
      updated = %{
        state
        | hooks: hooks ++ change.hooks,
          contribution_runtime: runtime,
          max_requests: state.max_requests || change.max_requests
      }

      {:ok, Core.put_evidence(updated, :harness_context, change.context)}
    end
  end
end
