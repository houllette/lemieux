if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TaskPanel do
    @moduledoc """
    Native session task list and live log inspector, opened by Shift+Up or its composer badge.

    Shift+Down closes either inspector pane; Esc remains available. Nested
    forms retain their own editing keys and Esc returns to the inspector,
    so extending a selection there cannot accidentally dismiss the tray.

    Rendering reads only cached state. Metadata, logs and human controls run in
    host tasks, with session and request tokens fencing late replies. Monitoring
    is independent of whether this panel is open, and opening it never invokes a
    model. The draft stays in its original editor throughout.
    """
    alias ExRatatui.Event.{Key, Mouse}
    alias ExRatatui.Layout.Rect
    alias ExRatatui.Widgets.Block
    alias Lemieux.CLI.Tasks
    alias Lemieux.Conversation
    alias Lemieux.TUI
    alias Lemieux.TUI.Choices
    alias Lemieux.TUI.Flash
    alias Lemieux.TUI.Keys
    alias Lemieux.TUI.Modal
    alias Lemieux.TUI.Pastes
    alias Lemieux.TUI.TaskForm
    alias Lemieux.TUI.TaskModels
    alias Lemieux.TUI.TaskPanel.View
    alias Lemieux.TUI.TaskSteer
    alias Lemieux.TUI.TeamSetup
    alias Lemieux.TUI.Transcript

    @doc false
    @spec reset(state :: TUI.t(), info :: map() | :unknown) :: TUI.t()
    def reset(state, info \\ :unknown) do
      state
      |> put_in(
        [Access.key!(:session_view), :tasks],
        default_cache(state.session, supported?(info))
      )
      |> refresh()
    end

    @doc false
    @spec cache(state :: TUI.t()) :: map()
    def cache(state),
      do: Map.get(state.session_view, :tasks) || default_cache(state.session, true)

    defp default_cache(session, supported?) do
      %{
        loaded?: false,
        session: session,
        token: nil,
        timer: nil,
        pending?: false,
        rows: [],
        details: %{},
        selected: nil,
        detail: nil,
        sources: [],
        monitoring?: false,
        supported?: supported?,
        error: nil
      }
    end

    defp supported?(:unknown), do: true

    defp supported?(%{supervisor: supervisor})
         when is_atom(supervisor) and not is_nil(supervisor),
         do: true

    defp supported?(_info), do: false

    @doc false
    @spec refresh(state :: TUI.t()) :: TUI.t()
    def refresh(%{resume: %{down: down}} = state) when not is_nil(down), do: disconnected(state)
    def refresh(%{session: nil} = state), do: state

    def refresh(state) do
      data = cache(state)

      cond do
        data.session != state.session ->
          reset(state)

        not data.supported? ->
          put_in(
            state.session_view[:tasks],
            %{data | error: View.describe(:native_tasks_unavailable)}
          )

        data.token != nil ->
          state

        true ->
          token = make_ref()

          state =
            put_in(state.session_view[:tasks], Map.merge(data, %{token: token, pending?: false}))

          models? = match?(%{kind: :tasks}, state.modal) and TaskModels.buttons(state) != []
          session = state.session
          selected = data.selected

          request(state, token, :snapshot, fn ->
            session |> Tasks.snapshot(selected) |> TaskModels.snapshot(session, models?)
          end)
      end
    end

    @doc false
    @spec maybe_refresh(state :: TUI.t()) :: TUI.t()
    def maybe_refresh(%{session: session, session_view: %{tasks: data}} = state)
        when not is_nil(session) do
      cond do
        # A member can wake while an earlier snapshot is still in flight.
        # Coalesce bursts into a single follow-up, even if that snapshot
        # comes back empty and would otherwise turn off polling.
        data.token != nil -> put_in(state.session_view[:tasks], Map.put(data, :pending?, true))
        data.loaded? and data.supported? and is_nil(data.timer) -> refresh(state)
        true -> state
      end
    end

    def maybe_refresh(state), do: state

    @doc false
    @spec tick(state :: TUI.t(), session :: pid(), token :: reference()) :: TUI.t()
    def tick(state, session, token) do
      data = cache(state)

      if state.session == session and data.timer == token do
        state
        |> put_in([Access.key!(:session_view), :tasks], %{data | timer: nil})
        |> refresh()
      else
        state
      end
    end

    @doc false
    @spec tick_reply(state :: TUI.t(), session :: pid(), token :: reference()) ::
            {:noreply, TUI.t()} | {:noreply, TUI.t(), keyword()}
    def tick_reply(state, session, token) do
      next = tick(state, session, token)

      if match?(%{kind: :tasks}, next.modal),
        do: {:noreply, next},
        else: {:noreply, next, render?: false}
    end

    @disconnected "This session is disconnected."

    @doc false
    @spec disconnected(state :: TUI.t()) :: TUI.t()
    def disconnected(state) do
      data = cache(state)
      rows = Enum.map(data.rows, &unavailable/1)
      detail = if data.detail, do: unavailable(data.detail)

      state =
        case state.modal do
          %{kind: :tasks} = modal ->
            %{state | modal: %{modal | operation: nil, confirm: nil, notice: @disconnected}}

          _other ->
            state
        end

      put_in(state.session_view[:tasks], %{
        data
        | token: nil,
          timer: nil,
          rows: rows,
          detail: detail,
          monitoring?: false,
          sources: [],
          error: @disconnected
      })
    end

    defp unavailable(row) do
      Map.merge(row, %{
        running?: false,
        steerable?: false,
        watching?: false,
        status: "unavailable",
        status_label: "Unavailable",
        active?: false,
        tracking_label: "Session disconnected"
      })
    end

    @doc false
    @spec answer(
            state :: TUI.t(),
            session :: pid(),
            token :: reference(),
            kind :: atom(),
            result :: term()
          ) :: TUI.t()
    def answer(state, session, token, :snapshot, result) do
      data = cache(state)

      if state.session == session and data.token == token do
        prev_commands = command_statuses(data.rows)
        data = %{data | token: nil, timer: nil}

        data =
          case result do
            {:ok, view} ->
              snapshot_data(data, view)

            {:error, :native_tasks_unavailable} ->
              %{data | supported?: false, error: View.describe(:native_tasks_unavailable)}

            {:error, reason} ->
              %{data | error: View.describe(reason)}
          end

        data =
          if should_poll?(state, data) do
            timer = make_ref()
            Process.send_after(self(), {:tasks_tick, session, timer}, 1000)
            %{data | timer: timer}
          else
            data
          end

        state = state |> reconcile(data) |> TaskModels.sync(result)
        results = command_statuses(data.rows)

        if results != [] and results != prev_commands,
          do: Transcript.complete_tasks(state, results),
          else: state
      else
        state
      end
    end

    def answer(
          %{session: session, modal: %{kind: :tasks, operation: token}} = state,
          session,
          token,
          :action,
          result
        ) do
      notice =
        case result do
          :ok -> Map.get(state.modal, :operation_notice, "Updated.")
          {:error, reason} -> View.describe(reason)
        end

      state = put_in(state.modal, %{state.modal | operation: nil, notice: notice})
      state = if result == :ok, do: put_in(state.modal.form, nil), else: state
      state = put_in(state.session_view[:tasks], %{cache(state) | token: nil})
      refresh(state)
    end

    def answer(state, _session, _token, _kind, _result), do: state

    @doc false
    @spec answer_reply(
            state :: TUI.t(),
            session :: pid(),
            token :: reference(),
            kind :: atom(),
            result :: term()
          ) :: {:noreply, TUI.t()} | {:noreply, TUI.t(), keyword()}
    def answer_reply(state, session, token, :snapshot, result) do
      open? = match?(%{kind: :tasks}, state.modal)
      prev_active = Enum.count(cache(state).rows, &working?/1)
      prev_lines = state.lines
      next = answer(state, session, token, :snapshot, result)
      next_active = Enum.count(cache(next).rows, &working?/1)

      if open? or prev_active != next_active or next.lines != prev_lines,
        do: {:noreply, next},
        else: {:noreply, next, render?: false}
    end

    def answer_reply(state, session, token, kind, result),
      do: {:noreply, answer(state, session, token, kind, result)}

    defp should_poll?(_state, %{supported?: false}), do: false
    defp should_poll?(%{modal: %{kind: :tasks}}, _data), do: true
    defp should_poll?(_state, %{pending?: true}), do: true
    defp should_poll?(_state, %{rows: rows}), do: Enum.any?(rows, &working?/1)

    defp command_statuses(rows) do
      rows
      |> Enum.filter(&(Map.get(&1, :kind) == :command and is_binary(Map.get(&1, :name))))
      |> Enum.map(&%{"name" => &1.name, "status" => Map.get(&1, :status_label, &1.status)})
    end

    defp snapshot_data(data, view) do
      details = Map.take(data.details, Enum.map(view.rows, & &1.id))
      details = if view.detail, do: Map.put(details, view.detail.id, view.detail), else: details
      Map.merge(data, Map.merge(view, %{error: nil, details: details, loaded?: true}))
    end

    @doc false
    @spec open(state :: TUI.t()) :: TUI.t()
    def open(state) do
      case decision(state, :open) do
        :allow ->
          state = %{
            state
            | modal: %{
                kind: :tasks,
                focus: :list,
                view: :active,
                content: :output,
                offset: 0,
                follow?: true,
                confirm: nil,
                form: nil,
                notice: nil,
                operation: nil,
                operation_notice: "Updated."
              }
          }

          refresh(state)

        {:deny, reason} ->
          Flash.show(state, reason)
      end
    end

    @doc false
    @spec title(state :: TUI.t(), width :: non_neg_integer()) :: [Block.Title.t()]
    defdelegate title(state, width), to: View

    @doc false
    @spec badge_at?(state :: TUI.t(), event :: Mouse.t(), panes :: map() | nil) :: boolean()
    defdelegate badge_at?(state, event, panes \\ nil), to: View

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(event, state) do
      if Keys.action(state.status.keys, event) == :tasks,
        do: {:noreply, Modal.close(state)},
        else: panel_key(event, state)
    end

    defp panel_key(%Key{code: "c", modifiers: ["ctrl"]}, state),
      do: {:noreply, Modal.close(state)}

    defp panel_key(_event, %{modal: %{operation: token, form: form}} = state)
         when not is_nil(token) and not is_nil(form), do: {:noreply, state}

    defp panel_key(%Key{kind: "repeat", code: code}, %{modal: %{confirm: confirm}} = state)
         when not is_nil(confirm) or code == " ", do: {:noreply, state}

    defp panel_key(event, %{modal: %{form: %{kind: :steer}}} = state),
      do: TaskSteer.key(event, state)

    defp panel_key(event, %{modal: %{form: %{kind: :team_model}}} = state),
      do: TaskModels.key(event, state, &operation/3)

    defp panel_key(event, %{modal: %{form: form}} = state) when not is_nil(form),
      do: TaskForm.key(event, state)

    defp panel_key(%Key{code: "down", modifiers: ["shift"]}, state),
      do: {:noreply, Modal.close(state)}

    defp panel_key(
           %Key{code: code, modifiers: []},
           %{modal: %{confirm: %{action: _, id: _}}} = state
         ),
         do: {:noreply, choose(state, if(code == "y", do: :confirm, else: :back))}

    defp panel_key(%Key{code: code, modifiers: []}, state) when code in ["esc", "q"],
      do: {:noreply, Modal.close(state)}

    defp panel_key(%Key{code: "enter", modifiers: []}, state),
      do: {:noreply, choose(state, :output)}

    defp panel_key(%Key{code: "tab", modifiers: []}, state),
      do:
        {:noreply,
         put_in(state.modal.focus, if(state.modal.focus == :list, do: :logs, else: :list))}

    defp panel_key(%Key{code: code, modifiers: []}, state) when code in ["1", "2"] do
      {:noreply, choose(state, if(code == "1", do: :active, else: :history))}
    end

    defp panel_key(%Key{code: code, modifiers: []}, state) when code in ["up", "down"] do
      by = if code == "up", do: -1, else: 1
      state = if state.modal.focus == :list, do: select(state, by), else: scroll(state, by)
      {:noreply, state}
    end

    defp panel_key(%Key{code: code, modifiers: []}, state)
         when code in ["page_up", "page_down", "home", "end"] do
      by =
        case code do
          "page_up" -> -10
          "page_down" -> 10
          "home" -> -1_000_000
          "end" -> 1_000_000
        end

      state = scroll(state, by)
      state = if code == "end", do: put_in(state.modal.follow?, true), else: state
      {:noreply, state}
    end

    defp panel_key(%Key{code: code, modifiers: []}, state) do
      action =
        %{
          "c" => :cancel,
          "s" => :stop,
          "w" => :watch,
          "f" => :follow_up,
          "x" => :clear,
          "a" => :add,
          "o" => :link,
          "r" => :refresh,
          "m" => :lead,
          "n" => :model,
          "g" => :start_team,
          "u" => :start_swarm,
          "v" => :inspect,
          "t" => :steer,
          "l" => :output
        }[code]

      {:noreply, choose(state, action)}
    end

    defp panel_key(_event, state), do: {:noreply, state}

    defp choose(state, :confirm) do
      %{action: action, id: id} = state.modal.confirm
      state |> put_in([Access.key!(:modal), :confirm], nil) |> act(action, id)
    end

    defp choose(state, :back), do: put_in(state.modal.confirm, nil)
    defp choose(state, :close), do: Modal.close(state)
    defp choose(state, :add), do: TaskForm.open(state)
    defp choose(state, :refresh), do: refresh(state)

    defp choose(state, :inspect) do
      row = selected(state)
      content = if row && row[:kind] == :agent, do: :instructions, else: :command
      choose(state, if(state.modal.content == :output, do: content, else: :output))
    end

    defp choose(state, content) when content in [:command, :instructions, :output] do
      state
      |> put_in([Access.key!(:modal), :content], content)
      |> put_in([Access.key!(:modal), :focus], :logs)
      |> put_in([Access.key!(:modal), :offset], 0)
      |> put_in([Access.key!(:modal), :follow?], content == :output)
    end

    defp choose(state, view) when view in [:active, :history] do
      state = put_in(state.modal.view, view)
      row = List.first(visible_rows(state))
      select_row(state, row)
    end

    defp choose(state, nil), do: state

    defp choose(%{modal: %{operation: operation}} = state, _action) when not is_nil(operation),
      do: state

    defp choose(state, action) when action in [:lead, :model], do: TaskModels.open(state, action)

    defp choose(state, action) when action in [:start_team, :start_swarm] do
      mode = if action == :start_team, do: "orchestrated", else: "swarm"

      if decision(state, :open) == :allow,
        do: TeamSetup.open(state, mode, Pastes.text(state)),
        else: state
    end

    defp choose(state, action), do: choose_row(state, action, selected(state))
    defp choose_row(state, _action, nil), do: state

    defp choose_row(state, action, row) do
      case View.unsupported_notice(action, row) do
        notice when is_binary(notice) -> put_in(state.modal.notice, notice)
        nil -> dispatch_row(state, action, row)
      end
    end

    defp dispatch_row(state, :steer, %{kind: :agent, steerable?: true} = row),
      do: TaskSteer.open(state, row)

    defp dispatch_row(state, action, row) when action in [:cancel, :clear] do
      put_in(state.modal.confirm, %{
        action: action,
        id: row.id,
        prompt:
          if(action == :cancel,
            do: View.cancel_prompt(row),
            else: "Clear retained logs? Transcript evidence is kept."
          )
      })
    end

    defp dispatch_row(state, action, row), do: act(state, action, row.id)

    defp act(state, action, id) do
      case decision(state, action) do
        :allow ->
          notice =
            if action == :cancel, do: "Stop requested; refreshing task status.", else: "Updated."

          operation(state, action_work(state, action, id), notice)

        {:deny, reason} ->
          put_in(state.modal.notice, reason)
      end
    end

    defp action_work(state, :link, _id), do: fn -> open_link(state, selected(state).url) end
    defp action_work(state, action, id), do: fn -> Tasks.action(state.session, id, action) end

    defp open_link(state, url) when is_binary(url) do
      case URI.parse(url) do
        %{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
          state.terminal.open_link.(url)

        _uri ->
          {:error, :no_run_link}
      end
    end

    defp open_link(_state, _url), do: {:error, :no_run_link}

    @doc false
    @spec add(state :: TUI.t(), source :: String.t(), values :: map(), follow_up? :: boolean()) ::
            TUI.t()
    def add(state, source, values, follow_up?) do
      work = fn -> Tasks.add(state.session, source, values, follow_up?) end
      submit(state, :add, work, "Updated.")
    end

    @doc false
    @spec steer(state :: TUI.t(), id :: String.t(), instruction :: String.t()) :: TUI.t()
    def steer(state, id, instruction) do
      work = fn -> Tasks.steer(state.session, id, instruction) end

      notice =
        if match?(%{agent_type: :team}, selected(state)),
          do: "Message sent to the member's inbox.",
          else: "Steering queued for the next model request."

      submit(state, :steer, work, notice)
    end

    defp submit(%{modal: %{operation: operation}} = state, _action, _work, _notice)
         when not is_nil(operation),
         do: state

    defp submit(state, action, work, notice) do
      case decision(state, action) do
        :allow -> operation(state, work, notice)
        {:deny, reason} -> put_in(state.modal.notice, reason)
      end
    end

    defp operation(state, work, notice) do
      token = make_ref()

      state =
        state
        |> put_in([Access.key!(:modal), :operation], token)
        |> put_in([Access.key!(:modal), :operation_notice], notice)

      request(state, token, :action, work)
    end

    defp request(state, token, kind, work) do
      app = self()
      session = state.session
      task = fn -> send(app, {:tasks_result, session, token, kind, work.()}) end

      if state.resume.task_supervisor,
        do: Task.Supervisor.start_child(state.resume.task_supervisor, task),
        else: Task.start(task)

      state
    end

    defp select(state, by) do
      data = cache(state)
      rows = visible_rows(state)
      index = Enum.find_index(rows, &(&1.id == data.selected)) || 0
      row = Enum.at(rows, min(max(index + by, 0), max(length(rows) - 1, 0)))
      select_row(state, row)
    end

    # Selection is immediate; a refresh only replaces that task's output.
    # Clearing the entire inspector between asynchronous replies caused flashes
    # of unrelated help text during rapid navigation. Cached output never crosses
    # task identities, and request tokens still fence late replies.
    defp select_row(state, row) do
      data = cache(state)
      detail = if row, do: Map.merge(Map.get(data.details, row.id, %{logs: nil}), row)
      data = %{data | selected: row && row.id, detail: detail, token: nil}
      content = selected_content(state.modal.content, row)

      state
      |> put_in([Access.key!(:session_view), :tasks], data)
      |> put_in([Access.key!(:modal), :content], content)
      |> put_in([Access.key!(:modal), :offset], 0)
      |> put_in([Access.key!(:modal), :follow?], content == :output)
      |> put_in([Access.key!(:modal), :notice], nil)
      |> refresh()
    end

    defp selected_content(:output, _row), do: :output
    defp selected_content(_content, %{kind: :agent}), do: :instructions
    defp selected_content(_content, %{command: command}) when is_binary(command), do: :command
    defp selected_content(_content, _row), do: :output

    defp scroll(state, by) do
      maximum = View.max_scroll(state)
      offset = if state.modal.follow?, do: maximum, else: state.modal.offset

      state
      |> put_in([Access.key!(:modal), :focus], :logs)
      |> put_in([Access.key!(:modal), :offset], min(max(offset + by, 0), maximum))
      |> put_in([Access.key!(:modal), :follow?], false)
    end

    @doc false
    @spec selected(state :: TUI.t()) :: map() | nil
    def selected(state), do: Enum.find(cache(state).rows, &(&1.id == cache(state).selected))

    @doc false
    @spec active?(row :: map()) :: boolean()
    def active?(row), do: Map.get(row, :active?, row.running? or row.watching?)

    # Retained specialists are still selectable in Active. An idle session
    # consumes no inference, so it should not animate the badge or poll.
    @doc false
    @spec working?(row :: map()) :: boolean()
    def working?(%{agent_type: :team} = row), do: row.running?
    def working?(row), do: active?(row)

    @doc false
    @spec visible_rows(state :: TUI.t()) :: [map()]
    def visible_rows(state),
      do: Enum.filter(cache(state).rows, &(active?(&1) == (state.modal.view == :active)))

    # Follow a selected activity into history when it finishes, keeping its
    # output on screen. A refresh must never replace it with a different job.
    defp reconcile(%{modal: %{kind: :tasks}} = state, data) do
      old = selected(state)
      new = Enum.find(data.rows, &(&1.id == data.selected))

      state =
        if old && new && active?(old) && not active?(new),
          do: put_in(state.modal.view, :history),
          else: state

      state = put_in(state.session_view[:tasks], data)

      if Enum.any?(visible_rows(state), &(&1.id == data.selected)),
        do: state,
        else: put_in(state.session_view[:tasks], %{data | selected: nil, detail: nil})
    end

    defp reconcile(state, data), do: put_in(state.session_view[:tasks], data)

    @doc false
    @spec decision(state :: TUI.t(), action :: atom()) :: :allow | {:deny, String.t()}
    def decision(state, action),
      do: Conversation.command_decision(Choices.command_policy(state), {:tasks, action})

    @doc false
    @spec paste(event :: term(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(_, %{modal: %{operation: token, form: form}} = state)
        when not is_nil(token) and not is_nil(form), do: {:noreply, state}

    def paste(event, %{modal: %{form: %{kind: :steer}}} = state),
      do: TaskSteer.paste(event, state)

    def paste(event, %{modal: %{form: %{kind: :team_model}}} = state),
      do: TaskModels.paste(event, state)

    def paste(event, %{modal: %{form: form}} = state) when not is_nil(form),
      do: TaskForm.paste(event, state)

    def paste(_event, state), do: {:noreply, state}

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(_, %{modal: %{operation: token, form: form}} = state)
        when not is_nil(token) and not is_nil(form), do: {:noreply, state}

    def mouse(event, %{modal: %{form: %{kind: :steer}}} = state),
      do: TaskSteer.mouse(event, state)

    def mouse(event, %{modal: %{form: %{kind: :team_model}}} = state),
      do: TaskModels.mouse(event, state)

    def mouse(event, %{modal: %{form: form}} = state) when not is_nil(form),
      do: TaskForm.mouse(event, state)

    def mouse(%Mouse{kind: kind}, state) when kind in ["scroll_up", "scroll_down"],
      do: {:noreply, scroll(state, if(kind == "scroll_up", do: -3, else: 3))}

    def mouse(%Mouse{kind: "down", button: "left"} = event, state) do
      case View.mouse_target(state, event) do
        {:button, action} ->
          {:noreply, choose(state, action)}

        {:list, index} ->
          current = Enum.find_index(visible_rows(state), &(&1.id == cache(state).selected)) || 0

          {:noreply,
           state |> put_in([Access.key!(:modal), :focus], :list) |> select(index - current)}

        :logs ->
          {:noreply, put_in(state.modal.focus, :logs)}

        :outside ->
          {:noreply, Modal.close(state)}

        :inside ->
          {:noreply, state}
      end
    end

    def mouse(_event, state), do: {:noreply, state}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), Rect.t()}]
    defdelegate render(state, panes), to: View

    @doc false
    @spec area(state :: TUI.t(), panes :: map()) :: Rect.t()
    defdelegate area(state, panes), to: View
  end
end
