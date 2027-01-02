if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.MCPInteraction do
    @moduledoc "Handles the MCP manager and add-server form for a TUI state."

    alias Lemieux.Conversation
    alias Lemieux.Conversation.Command.MCP
    alias Lemieux.Extensions.Workspace.Discovery
    alias Lemieux.MCP.Config, as: MCPConfig
    alias Lemieux.Session
    alias Lemieux.TUI.Choices
    alias Lemieux.TUI.Keys
    alias Lemieux.TUI.Lifecycle
    alias Lemieux.TUI.MCPForm
    alias Lemieux.TUI.MCPPanel
    alias Lemieux.TUI.MCPStatus
    alias Lemieux.TUI.QuestionInteraction
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.Wizard.Input

    @doc "While startup connections are pending, show their last reported progress immediately."
    @spec open(state :: Lemieux.TUI.t()) :: Lemieux.TUI.t()
    def open(state) do
      statuses =
        if state.session && state.session_view.mcp_ready?,
          do: Session.mcp_status(state.session),
          else: MCPStatus.statuses(state)

      state
      |> Choices.put_mcp_names(statuses)
      |> put_in([Access.key!(:tools), :mcp_flow], initial_flow(statuses))
    end

    @doc "Typed commands and manager hotkeys share the same worker and result handling."
    @spec command(state :: Lemieux.TUI.t(), effect :: Conversation.effect()) :: Lemieux.TUI.t()
    def command(state, effect) do
      action =
        case effect do
          {:mcp_add, path} -> {:mcp_add, Path.expand(path, state.references.cwd || File.cwd!())}
          _ -> effect
        end

      session = state.session
      work = fn -> MCP.apply_change(session, action) end
      ctx = %{policy: Choices.command_policy(state)}
      {:noreply, state} = mcp_change(open(state), action, work, ctx)
      state
    end

    @doc "Builds the initial MCP manager modal flow state for `statuses`."
    @spec initial_flow(statuses :: list()) :: map()
    def initial_flow(statuses) when is_list(statuses) do
      %{
        statuses: statuses,
        selected: 0,
        mode: :list,
        questionnaire: nil,
        notice: nil,
        busy?: false,
        confirm_remove: nil,
        confirm_delete: nil
      }
    end

    @doc false
    @spec key(ExRatatui.Event.Key.t(), map(), map()) :: tuple()
    def key(_event, %{tools: %{mcp_flow: %{busy?: true}}} = state, _ctx),
      do: {:noreply, state}

    def key(
          %ExRatatui.Event.Key{kind: "repeat", code: code},
          %{tools: %{mcp_flow: %{mode: :list}}} = state,
          _ctx
        )
        when code in ["d", "D", "enter", "a", "o", "r"], do: {:noreply, state}

    def key(event, %{tools: %{mcp_flow: %{mode: :add}}} = state, ctx),
      do: mcp_add_key(event, state, ctx)

    def key(event, %{tools: %{mcp_flow: %{mode: mode}}} = state, _ctx)
        when mode in [:tools, :tool], do: inspect_key(event, state)

    def key(%ExRatatui.Event.Key{code: "esc"}, state, ctx),
      do: ctx.continue.(put_in(state.tools.mcp_flow, nil))

    def key(%ExRatatui.Event.Key{code: code}, state, _ctx) when code in ["up", "down", "tab"] do
      flow = state.tools.mcp_flow
      count = length(flow.statuses)
      by = if(code == "up", do: -1, else: 1)
      selected = if(count == 0, do: 0, else: Integer.mod(flow.selected + by, count))

      updated =
        flow
        |> Map.put(:selected, selected)
        |> Map.put(:confirm_remove, nil)
        |> Map.put(:confirm_delete, nil)

      {:noreply, put_in(state.tools.mcp_flow, updated)}
    end

    def key(%ExRatatui.Event.Key{code: "a"}, state, _ctx) do
      {state, questionnaire} = Input.open(state, MCPForm.new(destinations(state)))

      flow =
        state.tools.mcp_flow
        |> Map.merge(%{
          mode: :add,
          questionnaire: questionnaire,
          notice: nil
        })

      {:noreply, put_in(state.tools.mcp_flow, flow)}
    end

    def key(%ExRatatui.Event.Key{code: code} = event, state, ctx)
        when code in ["enter", "d", "D", "r", "o"] do
      flow = state.tools.mcp_flow

      case Enum.at(flow.statuses, flow.selected) do
        nil -> {:noreply, state}
        server -> server_key(event, server, state, ctx)
      end
    end

    def key(event, state, ctx) do
      if Keys.action(state.status.keys, event) == :interrupt,
        do: ctx.interrupt.(state),
        else: {:noreply, state}
    end

    @doc false
    @spec mouse(ExRatatui.Event.Mouse.t(), map()) :: tuple()
    def mouse(_event, %{tools: %{mcp_flow: %{busy?: true}}} = state), do: {:noreply, state}

    def mouse(event, %{tools: %{mcp_flow: %{mode: :add, questionnaire: flow}}} = state),
      do: QuestionInteraction.mouse(event, state, flow)

    def mouse(%ExRatatui.Event.Mouse{kind: kind}, %{tools: %{mcp_flow: %{mode: :list}}} = state)
        when kind in ["scroll_up", "scroll_down"],
        do:
          key(
            %ExRatatui.Event.Key{code: if(kind == "scroll_up", do: "up", else: "down")},
            state,
            %{}
          )

    def mouse(%ExRatatui.Event.Mouse{kind: kind}, state)
        when kind in ["scroll_up", "scroll_down"],
        do:
          inspect_key(
            %ExRatatui.Event.Key{code: if(kind == "scroll_up", do: "up", else: "down")},
            state
          )

    def mouse(_event, state), do: {:noreply, state}

    defp inspect_key(%ExRatatui.Event.Key{code: "esc"}, state) do
      mode = if state.tools.mcp_flow.mode == :tool, do: :tools, else: :list
      {:noreply, put_in(state.tools.mcp_flow.mode, mode)}
    end

    defp inspect_key(%ExRatatui.Event.Key{code: "enter"}, state) do
      flow = state.tools.mcp_flow

      if flow.mode == :tools and is_map(flow.inspection) and flow.inspection.tools != [],
        do: {:noreply, put_in(state.tools.mcp_flow.mode, :tool)},
        else: {:noreply, state}
    end

    defp inspect_key(%ExRatatui.Event.Key{code: code}, state)
         when code in ["up", "down", "page_up", "page_down"] do
      flow = state.tools.mcp_flow
      by = if code in ["up", "page_up"], do: -1, else: 1

      if flow.mode == :tool do
        by = by * if(code in ["page_up", "page_down"], do: 8, else: 1)
        next = MCPPanel.scroll(flow, Screen.panes(state), by)
        {:noreply, put_in(state.tools.mcp_flow, next)}
      else
        count = if is_map(flow.inspection), do: length(flow.inspection.tools), else: 0
        selected = min(max(flow.tool_selected + by, 0), max(count - 1, 0))

        {:noreply,
         put_in(state.tools.mcp_flow, %{flow | tool_selected: selected, detail_scroll: 0})}
      end
    end

    defp inspect_key(_event, state), do: {:noreply, state}

    @doc false
    @spec inspection_result(map(), pid(), String.t(), term()) :: {:noreply, map()}
    def inspection_result(
          %{session: session, tools: %{mcp_flow: %{inspection_name: name} = flow}} = state,
          session,
          name,
          result
        ) do
      inspection =
        case result do
          {:ok, inspection} ->
            inspection

          {:error, reason} ->
            %{
              server: %{status: :failed, error: "Inspection unavailable: #{reason}"},
              tools: [],
              notices: []
            }
        end

      {:noreply, put_in(state.tools.mcp_flow, Map.put(flow, :inspection, inspection))}
    end

    def inspection_result(state, _session, _name, _result), do: {:noreply, state}

    defp prepare_inspection({:ok, inspection}) do
      {:ok,
       Map.update!(inspection, :tools, fn tools ->
         Enum.map(tools, &Map.put(&1, :detail_text, MCPPanel.describe_tool(&1)))
       end)}
    end

    defp prepare_inspection(error), do: error

    defp server_key(%{code: "enter"}, server, state, _ctx) do
      app = self()
      session = state.session

      Lifecycle.start_work(state, fn ->
        result =
          try do
            session |> Session.inspect_mcp(server.name) |> prepare_inspection()
          catch
            :exit, _reason -> {:error, :session_unavailable}
          end

        send(app, {:mcp_inspection, session, server.name, result})
      end)

      flow =
        Map.merge(state.tools.mcp_flow, %{
          mode: :tools,
          inspection: nil,
          inspection_name: server.name,
          tool_selected: 0,
          detail_scroll: 0
        })

      {:noreply, put_in(state.tools.mcp_flow, flow)}
    end

    defp server_key(%{code: "d", modifiers: ["shift"]}, server, state, ctx),
      do: server_key(%{code: "D"}, server, state, ctx)

    defp server_key(%{code: "D"}, %{name: name}, state, ctx) do
      path = mcp_config_path(state)

      if state.tools.mcp_flow.confirm_delete == name do
        mcp_change(
          state,
          {:mcp_delete, path, name},
          fn -> mcp_delete(state.session, path, name) end,
          ctx
        )
      else
        flow =
          state.tools.mcp_flow
          |> Map.put(:confirm_delete, name)
          |> Map.put(:confirm_remove, nil)
          |> Map.put(:notice, "Press Shift+D again to delete #{name} from #{path}.")

        {:noreply, put_in(state.tools.mcp_flow, flow)}
      end
    end

    defp server_key(%{code: "d"}, %{name: name}, state, ctx) do
      if state.tools.mcp_flow.confirm_remove == name do
        mcp_change(
          state,
          {:mcp_remove, name},
          fn -> Session.remove_mcp_server(state.session, name) end,
          ctx
        )
      else
        flow =
          state.tools.mcp_flow
          |> Map.put(:confirm_remove, name)
          |> Map.put(:confirm_delete, nil)
          |> Map.put(:notice, "Press d again to remove #{name} from this session.")

        {:noreply, put_in(state.tools.mcp_flow, flow)}
      end
    end

    defp server_key(%{code: "r"}, %{name: name}, state, ctx) do
      mcp_change(
        state,
        {:mcp_reconnect, name},
        fn -> Session.reconnect_mcp(state.session, name) end,
        ctx
      )
    end

    defp server_key(%{code: "o"}, server, state, ctx) do
      enabled? = not Map.get(server, :enabled?, true)

      mcp_change(
        state,
        {:mcp_toggle, server.name, enabled?},
        fn -> Session.set_mcp_enabled(state.session, server.name, enabled?) end,
        ctx
      )
    end

    defp mcp_add_key(event, state, ctx) do
      QuestionInteraction.handle(event, state, state.tools.mcp_flow.questionnaire, %{
        edit: ctx.edit,
        cancel: &cancel_add/1,
        submit: &mcp_save(&1, &2, ctx),
        validate: &MCPForm.validate/2,
        next: &next_step/2
      })
    end

    defp next_step(%{id: "transport"}, flow), do: MCPForm.expand_transport(flow)
    defp next_step(_, flow), do: flow

    defp cancel_add(state) do
      manager = state.tools.mcp_flow
      state = Input.restore(state, manager.questionnaire)

      {:noreply,
       put_in(state.tools.mcp_flow, %{manager | mode: :list, questionnaire: nil, notice: nil})}
    end

    # The scope and the path are part of the reviewed answer. A host with
    # no personal settings must never implicitly write to the repository.
    defp destinations(state) do
      config = Module.concat([Lemieux, CLI, Config])
      personal = state.references.config_path
      options = %{"session" => :session, "project" => mcp_config_path(state) |> Path.expand()}

      if is_binary(personal) and personal != "" and Code.ensure_loaded?(config) and
           function_exported?(config, :put_mcp_server, 2),
         do: Map.put(options, "personal", Path.expand(personal)),
         else: options
    end

    defp mcp_save(state, questionnaire, ctx) do
      scope = MCPForm.scope(questionnaire)
      reviewed = questionnaire.destinations[scope]

      if reviewed && reviewed == destinations(state)[scope] do
        connect(state, scope, reviewed, MCPForm.server(questionnaire), ctx)
      else
        {:noreply,
         put_in(state.tools.mcp_flow.notice, "The destination changed. Reopen Add to review it.")}
      end
    end

    defp connect(state, "session", :session, server, ctx) do
      mcp_change(
        state,
        {:mcp_add, :session, server["name"]},
        fn ->
          Session.add_mcp_servers(state.session, [server], interactive_auth: true)
        end,
        ctx
      )
    end

    defp connect(state, scope, path, raw, ctx) do
      {server, secrets} = MCPForm.withheld(raw)

      mcp_change(
        state,
        {:mcp_add, path, server["name"]},
        fn -> save_and_connect(state.session, scope, path, server, secrets) end,
        ctx,
        Enum.map(secrets, &elem(&1, 0))
      )
    end

    defp save_and_connect(session, scope, path, server, secrets) do
      with :ok <- save(scope, path, server) do
        Enum.each(secrets, fn {name, value} -> System.put_env(name, value) end)
        Session.add_mcp_servers(session, [server], interactive_auth: true)
      end
    end

    defp save("personal", path, server) do
      config = Module.concat([Lemieux, CLI, Config])
      config.put_mcp_server(path, server)
    end

    defp save("project", path, server), do: MCPConfig.put_server(path, server)

    defp mcp_config_path(state) do
      cwd = state.references.cwd || File.cwd!()

      state.references.mcp_config || Discovery.project_mcp_config(cwd) ||
        Path.join(cwd, ".mcp.json")
    end

    defp mcp_delete(session, path, name) do
      with {:ok, servers} <- MCPConfig.read(path),
           %{} = server <- Enum.find(servers, &(&1["name"] == name)),
           :ok <- Session.remove_mcp_server(session, name) do
        case MCPConfig.delete_server(path, name) do
          :ok ->
            :ok

          {:error, reason} ->
            Session.add_mcp_servers(session, [server])
            {:error, reason}
        end
      else
        nil -> {:error, "#{name} is not present in #{path}"}
        {:error, reason} -> {:error, reason}
      end
    end

    defp mcp_change(state, action, work, ctx, withheld \\ []) do
      policy_action =
        case action do
          {:mcp_toggle, name, _enabled?} -> {:mcp_reconnect, name}
          {:mcp_add, path, _name} -> {:mcp_add, path}
          {:mcp_delete, _path, name} -> {:mcp_remove, name}
          other -> other
        end

      case change_decision(state, ctx.policy, policy_action) do
        :allow ->
          app = self()
          session = state.session
          token = make_ref()

          Lifecycle.start_work(state, fn ->
            {result, statuses, tool_statuses} =
              try do
                result = work.()
                {result, Session.mcp_status(session), Session.tool_status(session)}
              catch
                :exit, _reason -> {{:error, :session_unavailable}, nil, nil}
              end

            send(app, {:mcp_ui_result, session, token, action, result, statuses, tool_statuses})
          end)

          flow =
            state.tools.mcp_flow
            |> Map.merge(%{
              busy?: true,
              notice: "Working…",
              confirm_remove: nil,
              confirm_delete: nil,
              pending_token: token,
              withheld: withheld
            })

          {:noreply, put_in(state.tools.mcp_flow, flow)}

        {:deny, reason} ->
          {:noreply, put_in(state.tools.mcp_flow.notice, reason)}
      end
    end

    defp change_decision(%{conversation: %{busy?: true}}, _, _),
      do: {:deny, "Wait for the current turn before changing servers."}

    defp change_decision(%{session: nil}, _, _), do: {:deny, "This session is disconnected."}

    defp change_decision(_, policy, action), do: Conversation.command_decision(policy, action)

    # A change the manager sent off finished. The menus and the tool statuses
    # are refreshed whether or not the manager is still open; the manager, if
    # it is, keeps a failed add open for correction. Replies
    # from another session or an earlier superseded request are ignored.
    @doc false
    @spec ui_result(
            state :: map(),
            session :: pid() | nil,
            token :: reference(),
            action :: term(),
            result :: term(),
            statuses :: list() | nil,
            tool_statuses :: list() | nil
          ) :: {:noreply, map()}
    def ui_result(
          %{session: session} = state,
          session,
          token,
          action,
          result,
          statuses,
          tool_statuses
        ) do
      flow = state.tools.mcp_flow

      if stale?(flow, token) do
        {:noreply, state}
      else
        state =
          state
          |> maybe_put_mcp_names(statuses)
          |> maybe_put_tool_statuses(tool_statuses)

        finish(state, flow, action, result, statuses)
      end
    end

    def ui_result(state, _session, _token, _action, _result, _statuses, _tool_statuses),
      do: {:noreply, state}

    defp stale?(nil, _), do: false
    defp stale?(%{mode: :add} = flow, token), do: is_nil(token) or flow[:pending_token] != token
    defp stale?(flow, token), do: flow[:pending_token] not in [nil, token]

    defp finish(state, nil, _, _, _), do: {:noreply, state}

    defp finish(state, %{mode: :add} = flow, action, {:error, _} = result, _) do
      manager =
        flow
        |> Map.drop([:withheld, :pending_token])
        |> Map.merge(%{busy?: false, notice: result_notice(action, result, flow.statuses)})

      {:noreply, put_in(state.tools.mcp_flow, manager)}
    end

    defp finish(state, flow, action, result, statuses) do
      next_statuses = if is_list(statuses), do: statuses, else: flow.statuses
      selected = min(flow.selected, max(length(next_statuses) - 1, 0))
      withheld = if result == :ok, do: Map.get(flow, :withheld, []), else: []
      notice = result_notice(action, result, next_statuses) <> exports(withheld)

      updated =
        %{
          flow
          | statuses: next_statuses,
            selected: selected,
            mode: :list,
            questionnaire: nil,
            busy?: false,
            confirm_remove: nil,
            confirm_delete: nil,
            notice: notice
        }
        |> Map.delete(:withheld)
        |> Map.delete(:pending_token)

      state = if flow.mode == :add, do: Input.restore(state, flow.questionnaire), else: state

      {:noreply, put_in(state.tools.mcp_flow, updated)}
    end

    defp maybe_put_mcp_names(state, statuses) when is_list(statuses),
      do: Choices.put_mcp_names(state, statuses)

    defp maybe_put_mcp_names(state, _statuses), do: state

    defp maybe_put_tool_statuses(state, statuses) when is_list(statuses),
      do: Choices.put_tool_statuses(state, statuses)

    defp maybe_put_tool_statuses(state, _statuses), do: state

    defp exports([]), do: ""

    defp exports(names),
      do:
        " Secrets were saved as references; export #{Enum.join(names, ", ")} before the next start."

    @doc false
    @spec result_notice(term(), term(), list()) :: String.t()
    def result_notice(_action, {:error, :server_disabled}, _statuses),
      do: "This server is off for this session. Press o to turn it on."

    def result_notice(_action, {:error, reason}, _statuses),
      do: "MCP: #{Conversation.describe(reason)}"

    def result_notice({:mcp_remove, name}, :ok, _statuses),
      do: "#{name} removed from this session."

    def result_notice({:mcp_delete, path, name}, :ok, _statuses),
      do: "#{name} deleted from #{path} and this session."

    def result_notice({:mcp_toggle, name, true}, :ok, _statuses),
      do: "#{name} is on for this session."

    def result_notice({:mcp_toggle, name, false}, :ok, _statuses),
      do: "#{name} is off for this session."

    def result_notice({:mcp_reconnect, name}, :ok, statuses) do
      case Enum.find(statuses, &(&1.name == name)) do
        %{error: error} when is_binary(error) -> "#{name}: #{error}"
        %{tool_count: 0} -> "#{name} connected, but no tools are available."
        %{enabled?: false} -> "#{name} is off for this session."
        %{tool_count: count} -> "#{name} connected with #{count} tools."
        _other -> "MCP status refreshed."
      end
    end

    def result_notice({:mcp_add, path}, :ok, _statuses),
      do: "Added servers from #{path} for this session."

    def result_notice({:mcp_add, path, name}, :ok, statuses) do
      destination =
        if path == :session,
          do: "Added #{name} for this session",
          else: "Saved #{name} to #{path}"

      case Enum.find(statuses, &(&1.name == name)) do
        %{error: error} when is_binary(error) -> "#{destination} · connection failed: #{error}"
        %{tool_count: 0} -> "#{destination} · no tools are available."
        %{tool_count: count} -> "#{destination} · #{count} tools available."
        _ -> "#{destination}."
      end
    end

    def result_notice(_action, :ok, _statuses), do: "MCP status updated."
  end
end
