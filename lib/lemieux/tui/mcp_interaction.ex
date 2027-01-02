if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.MCPInteraction do
    @moduledoc "Handles the MCP manager and add-server form for a TUI state."

    alias Lemieux.Conversation
    alias Lemieux.Conversation.Command.MCP
    alias Lemieux.Conversation.Messages
    alias Lemieux.Extensions.Workspace.Discovery
    alias Lemieux.MCP.Config, as: MCPConfig
    alias Lemieux.Session
    alias Lemieux.TUI.Choices
    alias Lemieux.TUI.Lifecycle
    alias Lemieux.TUI.MCPForm
    alias Lemieux.TUI.MCPPanel
    alias Lemieux.TUI.MCPPanel.Servers
    alias Lemieux.TUI.MCPStatus
    alias Lemieux.TUI.QuestionInteraction
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.Wizard.{Input, View}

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
        notice_offset: 0,
        busy?: false,
        confirm_remove: nil,
        confirm_delete: nil
      }
    end

    @doc false
    @spec key(ExRatatui.Event.Key.t(), map(), map()) :: tuple()
    def key(_event, %{tools: %{mcp_flow: %{busy?: true}}} = state, _ctx),
      do: {:noreply, state}

    def key(event, %{tools: %{mcp_flow: %{mode: :add}}} = state, ctx),
      do: mcp_add_key(event, state, ctx)

    def key(event, state, ctx) do
      action = control(Input.action(event, state), event)

      if state.tools.mcp_flow.mode == :list,
        do: list(action, state, ctx),
        else: inspect_key(action, state)
    end

    defp control(:edit, %{code: "d", modifiers: ["shift"], kind: "press"}), do: :delete

    defp control(:edit, %{code: "D", modifiers: mods, kind: "press"})
         when mods in [[], ["shift"]], do: :delete

    defp control(:edit, %{code: key, modifiers: [], kind: "press"}),
      do: Map.get(%{"a" => :add, "d" => :remove, "r" => :reconnect, "o" => :toggle}, key)

    defp control(action, _), do: action

    defp list(:interrupt, state, ctx), do: ctx.interrupt.(state)

    defp list(:cancel, state, ctx) do
      flow = state.tools.mcp_flow

      if Servers.confirming?(flow),
        do: {:noreply, put_in(state.tools.mcp_flow, reset(flow))},
        else: ctx.continue.(put_in(state.tools.mcp_flow, nil))
    end

    defp list({:server, index}, state, _ctx) do
      flow = reset(state.tools.mcp_flow)
      {:noreply, put_in(state.tools.mcp_flow, %{flow | selected: index})}
    end

    defp list(action, state, ctx) when action in [:page_up, :page_down] do
      view = Servers.current(state)
      by = if action == :page_up, do: -1, else: 1

      if view.last > 0 do
        offset = min(max(view.offset + by * view.step, 0), view.last)
        {:noreply, put_in(state.tools.mcp_flow.notice_offset, offset)}
      else
        last = max(0, length(state.tools.mcp_flow.statuses) - 1)
        index = min(max(state.tools.mcp_flow.selected + by * view.page, 0), last)
        list({:server, index}, state, ctx)
      end
    end

    defp list(action, state, ctx) when action in [:up, :down, :tab] do
      flow = state.tools.mcp_flow
      by = if action == :up, do: -1, else: 1
      index = Integer.mod(flow.selected + by, max(1, length(flow.statuses)))
      list({:server, index}, state, ctx)
    end

    defp list(action, state, ctx)
         when action in [:add, :enter, :delete, :remove, :reconnect, :toggle] do
      flow = state.tools.mcp_flow

      if Servers.enabled?(state, action),
        do: server_key(action, Enum.at(flow.statuses, flow.selected), state, ctx),
        else: {:noreply, state}
    end

    defp list(_, state, _ctx), do: {:noreply, state}

    defp reset(flow),
      do: %{flow | confirm_remove: nil, confirm_delete: nil, notice: nil, notice_offset: 0}

    @doc false
    @spec mouse(ExRatatui.Event.Mouse.t(), map(), map()) :: tuple()
    def mouse(event, state, ctx \\ %{})
    def mouse(_event, %{tools: %{mcp_flow: %{busy?: true}}} = state, _ctx), do: {:noreply, state}

    def mouse(event, %{tools: %{mcp_flow: %{mode: :add, questionnaire: flow}}} = state, _ctx),
      do: QuestionInteraction.mouse(event, state, flow)

    def mouse(event, %{tools: %{mcp_flow: %{mode: :list}}} = state, ctx) do
      action =
        case event do
          %{kind: "scroll_up"} ->
            if Servers.current(state).last > 0, do: :page_up, else: :up

          %{kind: "scroll_down"} ->
            if Servers.current(state).last > 0, do: :page_down, else: :down

          %{kind: "down", button: "left"} ->
            View.hit(Servers.current(state).items, event)

          _ ->
            nil
        end

      list(action, state, ctx)
    end

    def mouse(%{kind: "scroll_up"}, state, _ctx), do: inspect_key(:up, state)
    def mouse(%{kind: "scroll_down"}, state, _ctx), do: inspect_key(:down, state)

    def mouse(%{kind: "down", button: "left"} = event, state, _ctx),
      do: inspect_key(MCPPanel.hit(state, event), state)

    def mouse(_, state, _ctx), do: {:noreply, state}

    defp inspect_key(:cancel, state) do
      mode = if state.tools.mcp_flow.mode == :tool, do: :tools, else: :list
      {:noreply, put_in(state.tools.mcp_flow.mode, mode)}
    end

    defp inspect_key({:tool, index}, state) do
      flow = %{state.tools.mcp_flow | tool_selected: index, detail_scroll: 0}
      {:noreply, put_in(state.tools.mcp_flow, flow)}
    end

    defp inspect_key(:enter, state) do
      flow = state.tools.mcp_flow

      if flow.mode == :tools and is_map(flow.inspection) and flow.inspection.tools != [] and
           MCPPanel.visible?(Screen.panes(state)),
         do: {:noreply, put_in(state.tools.mcp_flow.mode, :tool)},
         else: {:noreply, state}
    end

    defp inspect_key(code, state) when code in [:up, :down, :page_up, :page_down] do
      flow = state.tools.mcp_flow
      by = if code in [:up, :page_up], do: -1, else: 1

      by =
        by * if(code in [:page_up, :page_down], do: MCPPanel.page(Screen.panes(state)), else: 1)

      if flow.mode == :tool or match?(%{tools: []}, flow.inspection) do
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
    @spec inspection_result(map(), pid(), String.t(), reference(), term()) :: {:noreply, map()}
    def inspection_result(
          %{
            session: session,
            tools: %{
              mcp_flow: %{mode: :tools, inspection_name: name, inspection_token: token} = flow
            }
          } = state,
          session,
          name,
          token,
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

      {:noreply,
       put_in(state.tools.mcp_flow, %{flow | inspection: inspection, inspection_token: nil})}
    end

    def inspection_result(state, _session, _name, _token, _result), do: {:noreply, state}

    defp prepare_inspection({:ok, inspection}) do
      {:ok,
       Map.update!(inspection, :tools, fn tools ->
         Enum.map(tools, &Map.put(&1, :detail_text, MCPPanel.describe_tool(&1)))
       end)}
    end

    defp prepare_inspection(error), do: error

    defp server_key(:add, _server, state, _ctx) do
      {state, questionnaire} = Input.open(state, MCPForm.new(destinations(state)))
      flow = reset(state.tools.mcp_flow)
      {:noreply, put_in(state.tools.mcp_flow, %{flow | mode: :add, questionnaire: questionnaire})}
    end

    defp server_key(_, nil, state, _ctx), do: {:noreply, state}

    defp server_key(:enter, server, state, _ctx) do
      token = make_ref()
      app = self()
      session = state.session

      Lifecycle.start_work(state, fn ->
        result =
          try do
            session |> Session.inspect_mcp(server.name) |> prepare_inspection()
          catch
            :exit, _reason -> {:error, :session_unavailable}
          end

        send(app, {:mcp_inspection, session, server.name, token, result})
      end)

      flow =
        Map.merge(reset(state.tools.mcp_flow), %{
          mode: :tools,
          inspection_token: token,
          inspection: nil,
          inspection_name: server.name,
          tool_selected: 0,
          detail_scroll: 0
        })

      {:noreply, put_in(state.tools.mcp_flow, flow)}
    end

    defp server_key(:delete, %{name: name}, state, ctx) do
      path = Path.expand(mcp_config_path(state))

      if state.tools.mcp_flow.confirm_delete == {name, path} do
        mcp_change(
          state,
          {:mcp_delete, path, name},
          fn -> mcp_delete(state.session, path, name) end,
          ctx
        )
      else
        flow =
          state.tools.mcp_flow
          |> Map.put(:notice_offset, 0)
          |> Map.put(:confirm_delete, {name, path})
          |> Map.put(:confirm_remove, nil)
          |> Map.put(:notice, "Press Shift+D again to delete #{name} from\n#{path}")

        {:noreply, put_in(state.tools.mcp_flow, flow)}
      end
    end

    defp server_key(:remove, %{name: name}, state, ctx) do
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
          |> Map.put(:notice_offset, 0)
          |> Map.put(:confirm_remove, name)
          |> Map.put(:confirm_delete, nil)
          |> Map.put(:notice, "Press d again to remove #{name} from this session.")

        {:noreply, put_in(state.tools.mcp_flow, flow)}
      end
    end

    defp server_key(:reconnect, %{name: name}, state, ctx) do
      mcp_change(
        state,
        {:mcp_reconnect, name},
        fn -> Session.reconnect_mcp(state.session, name) end,
        ctx
      )
    end

    defp server_key(:toggle, server, state, ctx) do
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
              notice_offset: 0,
              confirm_remove: nil,
              confirm_delete: nil,
              pending_token: token,
              withheld: withheld
            })

          {:noreply, put_in(state.tools.mcp_flow, flow)}

        {:deny, reason} ->
          {:noreply,
           put_in(state.tools.mcp_flow, %{reset(state.tools.mcp_flow) | notice: reason})}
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
      selected = selection(flow, action, result, next_statuses)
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

    # A typed reconnect can address an off-screen server. A hint to turn it
    # on with o must act on that server, even if the list has been reordered.
    defp selection(flow, action, result, statuses) do
      name =
        target(action, result, statuses) || get_in(Enum.at(flow.statuses, flow.selected), [:name])

      Enum.find_index(statuses, &(&1.name == name)) ||
        min(flow.selected, max(length(statuses) - 1, 0))
    end

    defp target({:mcp_reconnect, :all}, :ok, statuses),
      do: Enum.find_value(statuses, &if(failed?(&1), do: &1.name))

    defp target({:mcp_reconnect, name}, _, _) when is_binary(name), do: name
    defp target({:mcp_toggle, name, _}, _, _), do: name
    defp target({:mcp_add, _, name}, _, _), do: name

    defp target({:mcp_add, _}, {:ok, names}, statuses) do
      imported = imported(statuses, names)
      server = Enum.find(imported, List.first(imported), &failed?/1)
      server && server.name
    end

    defp target(_, _, _), do: nil

    defp imported(statuses, names) do
      wanted = MapSet.new(names)
      Enum.filter(statuses, &MapSet.member?(wanted, &1.name))
    end

    defp failed?(status), do: status[:enabled?] != false and is_binary(status[:error])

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
    @spec result_notice(action :: term(), result :: term(), statuses :: list()) :: String.t()
    def result_notice({:mcp_reconnect, name}, {:error, :server_disabled}, statuses)
        when is_binary(name) do
      hint = if Enum.any?(statuses, &(&1.name == name)), do: " Press o to turn it on.", else: ""
      "#{Screen.printable(name)} is off for this session." <> hint
    end

    def result_notice(_action, {:error, :server_disabled}, _statuses),
      do: "This server is off for this session."

    def result_notice({action, name}, {:error, :unknown_server}, _statuses)
        when action in [:mcp_reconnect, :mcp_remove] and is_binary(name),
        do: "No MCP server named #{Screen.printable(name)} in this session."

    def result_notice(_action, {:error, :unknown_server}, _statuses),
      do: "This server is no longer in the session."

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

    def result_notice({:mcp_reconnect, :all}, :ok, statuses) do
      enabled = Enum.reject(statuses, &(&1[:enabled?] == false))

      case length(enabled) do
        0 -> "No enabled MCP servers to reconnect."
        count -> "Refreshed #{count} #{Messages.plural(count, "server")}" <> errors(enabled)
      end
    end

    def result_notice({:mcp_reconnect, name}, :ok, statuses) do
      case Enum.find(statuses, &(&1.name == name)) do
        %{enabled?: false} ->
          "#{name} is off for this session."

        %{error: error} when is_binary(error) ->
          "#{name}: #{error}"

        %{tool_count: 0} ->
          "#{name} connected, but no tools are available."

        %{tool_count: count} ->
          "#{name} connected with #{count} #{Messages.plural(count, "tool")}."

        _other ->
          "MCP status refreshed."
      end
    end

    def result_notice({:mcp_add, path}, {:ok, []}, _), do: "No MCP servers in #{path}."

    def result_notice({:mcp_add, path}, {:ok, names}, statuses) do
      count = length(names)
      problems = errors(imported(statuses, names))
      "Loaded #{count} #{Messages.plural(count, "server")} for this session#{problems}\n#{path}"
    end

    def result_notice({:mcp_add, path, name}, :ok, statuses) do
      destination =
        if path == :session,
          do: "Added #{name} for this session",
          else: "Saved #{name} to #{path}"

      case Enum.find(statuses, &(&1.name == name)) do
        %{enabled?: false} ->
          "#{destination}\n#{name} is off for this session."

        %{error: error} when is_binary(error) ->
          "#{destination}\nconnection failed: #{error}"

        %{tool_count: 0} ->
          "#{destination}\nThere are no tools available."

        %{tool_count: count} ->
          "#{destination} · #{count} #{Messages.plural(count, "tool")} available."

        _ ->
          "#{destination}."
      end
    end

    def result_notice(_action, :ok, _statuses), do: "MCP status updated."

    defp errors(statuses) do
      case Enum.count(statuses, &failed?/1) do
        0 -> "."
        count -> " · #{count} connection #{Messages.plural(count, "error")}"
      end
    end
  end
end
