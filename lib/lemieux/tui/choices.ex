# What the menus offer and what the session will accept from this screen: the
# model catalog, tool statuses, the command policy, and the Elixir tool mode.
if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Choices do
    @moduledoc "Keeps a `Lemieux.TUI`'s menus and command policy in step with its session."

    alias Lemieux.Conversation
    alias Lemieux.ModelSpec
    alias Lemieux.Session
    alias Lemieux.Tools
    alias Lemieux.TUI
    alias Lemieux.TUI.CatalogState
    alias Lemieux.TUI.Composer
    alias Lemieux.TUI.Editor
    alias Lemieux.TUI.ToolsPanel
    alias Lemieux.TUI.Transcript

    # `/elixir` swaps the catalog for a tool the host profile may refuse, and a
    # command that can only fail should not be in the menu offering it. The command
    # list, `/help` and `Lemieux.TUI.Effects` all consult this one function, so
    # hiding it and explaining it cannot disagree.
    @doc false
    @spec command_policy(TUI.t()) :: Conversation.command_policy()
    def command_policy(state) do
      policy = state.tool_choices.command_policy

      host = fn
        {:set_fast_mode, _mode} when state.catalog.fast_modes == [] ->
          {:deny, "fast mode is not supported by this model and provider"}

        action ->
          Conversation.command_decision(policy, action)
      end

      case state.tool_choices.elixir do
        :allow ->
          host

        {:deny, reason} ->
          message = "the elixir tool is not available here: #{Conversation.denial(reason)}"

          fn
            :toggle_elixir_mode -> {:deny, message}
            action -> Conversation.command_decision(host, action)
          end
      end
    end

    @doc false
    @spec tool_statuses(TUI.t()) :: [Session.tool_status()]
    def tool_statuses(state), do: state.tool_choices.statuses

    @doc false
    @spec put_tool_statuses(TUI.t(), [Session.tool_status()]) :: TUI.t()
    def put_tool_statuses(state, statuses) do
      previous = tool_statuses(state)
      state = install_tool_statuses(state, statuses)

      # Catalog.models/1 requires tool support exactly when at least one
      # tool is enabled. Changing between two nonempty sets costs no lookup.
      if state.catalog.choice_model && enabled?(previous) != enabled?(statuses) do
        provider = ModelSpec.provider(state.conversation.model)
        lists = model_lists(state.session, provider)
        catalog = %{state.catalog | models_by_provider: lists.models_by_provider}
        %{state | catalog: CatalogState.merge(catalog, provider, lists.providers, lists.models)}
      else
        state
      end
    end

    defp enabled?(statuses), do: Enum.any?(statuses, & &1.enabled?)

    @doc false
    @spec install_tool_statuses(state :: TUI.t(), statuses :: [Session.tool_status()]) :: TUI.t()
    def install_tool_statuses(state, statuses),
      do: state |> put_in([Access.key!(:tool_choices), :statuses], statuses) |> ToolsPanel.sync()

    # `/mcp remove` and `/mcp reconnect` take a configured server's name, and
    # nobody types one from memory. Kept in the catalog with the other menu
    # sources rather than asked for while drawing: completions run on every
    # keystroke, and `Session.mcp_status/1` is a call.
    @doc false
    @spec put_mcp_names(TUI.t(), list()) :: TUI.t()
    def put_mcp_names(state, statuses),
      do: put_in(state.catalog.mcp, CatalogState.server_names(statuses))

    # A single compatible list supplies both menus. The presentation metadata
    # also belongs to the catalog, not to each effort or selected model.
    @doc false
    @spec catalog(session :: pid(), provider :: String.t() | nil) :: map()
    def catalog(session, provider) do
      Map.put(model_lists(session, provider), :model_metadata, Session.model_metadata(session))
    end

    defp model_lists(session, provider) do
      models = Session.available_models(session)
      grouped = Enum.group_by(models, &ModelSpec.provider/1)

      %{
        models_by_provider: grouped,
        providers:
          models |> Enum.map(&ModelSpec.provider/1) |> Enum.reject(&is_nil/1) |> Enum.uniq(),
        models: if(provider, do: Map.get(grouped, provider, []), else: models)
      }
    end

    @doc false
    @spec refresh_choices(state :: TUI.t()) :: TUI.t()
    def refresh_choices(%TUI{session: nil} = state), do: state

    def refresh_choices(state) do
      model = state.conversation.model
      details = catalog(state.session, ModelSpec.provider(model))
      catalog = Map.merge(state.catalog, details)

      %{
        state
        | catalog: CatalogState.select(catalog, model, Session.model_options(state.session))
      }
    end

    # The command acknowledgement opens the next menu immediately. A matching
    # event can then arrive, or another host can be the one changing the model.
    @doc false
    @spec selected(state :: TUI.t(), model :: String.t()) :: TUI.t()
    def selected(state, model) do
      state = put_in(state.catalog.discovery_ref, nil)

      cond do
        state.catalog.choice_model == model or is_nil(state.session) ->
          state

        is_nil(state.catalog.choice_model) ->
          refresh_choices(put_in(state.conversation.model, model))

        true ->
          options = Session.model_options(state.session)
          catalog = CatalogState.select(state.catalog, model, options)
          %{state | catalog: catalog, conversation: %{state.conversation | model: model}}
      end
    end

    @doc false
    @spec open_model_completions(state :: TUI.t()) :: TUI.t()
    def open_model_completions(state) do
      :ok = Editor.replace(state.input, "/model ")
      Composer.edited(%{state | model_tab: "Automatic"})
    end

    # The model ends the flow: the levels belong to it, so a switch both changes
    # which are offered and resets which is current, and opening the menu is the only
    # thing that says either. A model with no levels ends with an empty box rather
    # than a command whose menu is empty, which reads as a broken one. Reached from
    # `/model` typed directly as well as from `/provider`, so the flow is one however
    # far into it somebody started.
    @doc false
    @spec open_effort_completions(TUI.t()) :: TUI.t()
    def open_effort_completions(%TUI{catalog: %{efforts: []}} = state), do: state

    def open_effort_completions(state) do
      :ok = Editor.replace(state.input, "/effort ")

      Composer.edited(state)
    end

    # A host's model discovery arriving late — an Ollama list, say — merged
    # into what the menus offer for the current provider. Specs, and the
    # host's `{:preferred, spec}`, which `CatalogState.discover/3` puts first.
    @doc false
    @spec discovered(TUI.t(), [CatalogState.discovery()]) :: TUI.t()
    def discovered(state, models) do
      provider = ModelSpec.provider(state.conversation.model)
      catalog = CatalogState.discover(state.catalog, models, provider)
      %{state | catalog: catalog}
    end

    @doc false
    @spec selection_preferences(TUI.t()) :: map()
    def selection_preferences(state), do: CatalogState.selection_preferences(state.catalog)

    @doc false
    @spec elixir_mode(TUI.t(), [String.t()]) :: TUI.t()
    def elixir_mode(state, names), do: %{state | elixir_mode?: elixir_mode?(names)}

    @doc false
    @spec toggle_elixir_mode(TUI.t()) :: TUI.t()
    def toggle_elixir_mode(state) do
      # Read back before the swap, every time. The host built the delegate tool
      # (`Lemieux.CLI.Runtime.configure_delegation/4`) and handed it to the
      # session in `:tools`; the list this function passes must carry it on,
      # and a swap that omitted it would leave the session unable to delegate
      # for the rest of its life.
      state = remember_delegation(state)

      tools =
        if state.elixir_mode?,
          do: standard_tools(state),
          else: [Tools.Eval, Tools.AskUser] ++ List.wrap(state.tool_choices.delegation)

      case Session.set_tools(state.session, tools) do
        {:ok, names} ->
          elixir_mode(state, names)

        {:error, reason} ->
          Transcript.say(
            state,
            :lmx,
            "could not switch tool mode: #{Conversation.describe(reason)}"
          )
      end
    end

    # What `/elixir` off goes back to. The `delegate` tool is a struct the host
    # built and handed to the session in `:tools`; `:delegation` is the one the
    # session held when the mode went on, read back so the mode can restore it.
    # Without it, toggling the mode left the session unable to delegate for the
    # rest of its life.
    defp standard_tools(state),
      do: state.tool_choices.standard ++ List.wrap(state.tool_choices.delegation)

    defp remember_delegation(%TUI{session: nil} = state), do: state

    defp remember_delegation(state) do
      delegate =
        state.session
        |> Session.tools()
        |> Enum.find(&(Lemieux.Tool.name(&1) in ["subagents", "delegate"]))

      put_in(state.tool_choices.delegation, delegate)
    end

    defp elixir_mode?(names) when is_list(names), do: Conversation.elixir_mode?(names)
  end
end
