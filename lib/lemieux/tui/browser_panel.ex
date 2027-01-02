if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.BrowserPanel do
    @moduledoc """
    Edits a browser grant in a local draft. The host owns persistence,
    validates the candidate and installs it on the idle session. Status
    checks and saves run off the screen, scoped to one panel opening.
    """
    alias ExRatatui.Event.{Key, Mouse}
    alias Lemieux.CLI.Browser.Controls
    alias Lemieux.Conversation
    alias Lemieux.Extensions.Browser.Actions
    alias Lemieux.TUI
    alias Lemieux.TUI.{BrowserForm, Choices, Flash, Keys, Lifecycle, Modal, Screen, Takeover}
    alias Lemieux.TUI.BrowserPanel.View

    @doc false
    @spec open(state :: TUI.t()) :: TUI.t()
    def open(state) do
      control = state.tool_choices.browser
      env = state.references.environment
      session = state.session

      cond do
        not control_available?(state) ->
          Flash.show(state, "Browser settings unavailable here.")

        state.resume.busy? ->
          Flash.show(state, "Wait for the session to open.")

        state.conversation.busy? ->
          Flash.show(state, "Wait for this turn to finish.")

        true ->
          modal = %{
            kind: :browser,
            session: session,
            token: nil,
            index: 0,
            original: nil,
            draft: nil,
            edit: nil,
            advanced?: false,
            notice: nil,
            custom_engine: control.custom_engine,
            save?: is_binary(control.path)
          }

          request(%{state | modal: modal}, fn -> Controls.read(control, session, env) end)
      end
    end

    defp control_available?(state) do
      policy = Choices.command_policy(state)

      is_map(state.tool_choices.browser) and is_pid(state.session) and is_nil(state.resume.down) and
        Conversation.command_decision(policy, :browser_settings) == :allow
    end

    defp request(state, work) do
      app = self()
      token = make_ref()
      session = state.session

      Lifecycle.start_work(state, fn ->
        result =
          try do
            work.()
          catch
            :exit, _reason -> {:error, :disconnected}
          end

        send(app, {:browser_panel_result, session, token, result})
      end)

      put_in(state.modal.token, token)
    end

    @doc false
    @spec answer(state :: TUI.t(), session :: pid(), token :: reference(), result :: term()) ::
            TUI.t()
    def answer(
          %{session: session, modal: %{kind: :browser, session: session, token: token}} = state,
          session,
          token,
          result
        ) do
      finish(put_in(state.modal.token, nil), result)
    end

    def answer(state, _, _, _), do: state

    defp finish(state, {:ok, %{choice: choice} = result}) do
      put_in(state.modal, %{state.modal | original: result, draft: choice})
    end

    defp finish(state, {:ok, result}) do
      standard = Controls.standard(state.tool_choices.standard, result.config)
      choices = %{state.tool_choices | standard: standard, browser: result.control}
      resume = Map.merge(state.resume, result.callbacks || %{})
      state = %{state | tool_choices: choices, resume: resume}
      state = put_in(state.session_view.request_cap, result.cap)

      state = Choices.put_tool_statuses(state, result.statuses)
      finish_save(state, result, result.saved)
    end

    defp finish(%{modal: %{draft: nil}} = state, {:error, error}),
      do: state |> Modal.close() |> Flash.show(describe(error))

    defp finish(state, {:error, error}), do: put_in(state.modal.notice, describe(error))

    # The file may become unwritable between validation and the atomic
    # write. Retrying the save must not discard another tab or reset limits.
    defp finish_save(state, result, {:error, _reason}) do
      modal = state.modal
      status = %{state: :pending, message: "Applied to this session only"}

      active = %{
        modal.original
        | choice: modal.draft,
          id: result.config && result.config.id,
          status: status
      }

      put_in(state.modal, %{
        modal
        | original: active,
          notice: "Save failed. Check the config file and retry or press Esc."
      })
    end

    defp finish_save(state, result, saved) do
      label = if result.config, do: to_string(result.config.engine), else: "off"
      scope = if saved == :saved, do: "saved as default", else: "this session"
      state |> Modal.close() |> Flash.show("Browser #{label} · #{scope}")
    end

    defp describe(message) when is_binary(message), do: message
    defp describe(:busy), do: "Wait for this turn to finish."
    defp describe(:disconnected), do: "Session disconnected."
    defp describe(:stale_catalog), do: "Tools changed. Reopen /browser."
    defp describe({:tools_disallowed, _}), do: "Unavailable under this host profile."
    defp describe(_), do: "Browser change refused. Check the session and tool policy."

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(_event, %{modal: %{token: token, draft: draft}} = state)
        when not is_nil(token) and not is_nil(draft), do: {:noreply, state}

    def key(event, state) do
      action = Keys.action(state.status.keys, event)
      modal = state.modal

      next =
        cond do
          action == :interrupt ->
            Modal.close(state)

          action == :dismiss and modal.edit != nil ->
            put_in(state.modal, %{modal | edit: nil, notice: nil})

          action == :dismiss ->
            Modal.close(state)

          is_nil(modal.draft) ->
            state

          not View.usable?(View.geometry(modal, Screen.panes(state))) ->
            state

          modal.edit != nil ->
            edit(state, event, action)

          true ->
            navigate(state, event, action)
        end

      {:noreply, next}
    end

    defp navigate(state, %Key{kind: "repeat", code: code}, _) when code in ["a", "s", " "],
      do: state

    defp navigate(state, _, :previous), do: move(state, -1)
    defp navigate(state, _, :next), do: move(state, 1)
    defp navigate(state, _, :submit), do: choose(state)
    defp navigate(state, %Key{code: "tab"}, _), do: move(state, 1)
    defp navigate(state, %Key{code: "back_tab"}, _), do: move(state, -1)
    defp navigate(state, %Key{code: " ", modifiers: []}, _), do: choose(state)
    defp navigate(state, %Key{code: "a", modifiers: []}, _), do: apply_choice(state, false)
    defp navigate(state, %Key{code: "s", modifiers: []}, _), do: apply_choice(state, true)
    defp navigate(state, _, _), do: state

    defp move(state, by) do
      index = Integer.mod(state.modal.index + by, length(BrowserForm.rows(state.modal)))
      put_in(state.modal, %{state.modal | index: index, notice: nil})
    end

    defp choose(state) do
      modal = state.modal
      {key, _, _, _} = Enum.at(BrowserForm.rows(modal), modal.index)
      put_in(state.modal, BrowserForm.choose(%{modal | notice: nil}, key))
    end

    defp apply_choice(%{modal: %{save?: false}} = state, true),
      do: put_in(state.modal.notice, "No config file. Press a to apply to this session.")

    defp apply_choice(state, save?) do
      %{original: original, draft: choice} = state.modal
      control = state.tool_choices.browser
      session = state.session

      case allowed(state, choice) do
        :allow ->
          request(state, fn -> Controls.change(control, session, original, choice, save?) end)

        {:deny, reason} ->
          put_in(state.modal.notice, reason)
      end
    end

    defp allowed(state, choice) do
      cond do
        not control_available?(state) -> {:deny, "Browser settings unavailable here."}
        state.conversation.busy? -> {:deny, describe(:busy)}
        true -> check_changes(Choices.command_policy(state), state.modal.original.choice, choice)
      end
    end

    defp check_changes(policy, previous, choice) do
      enabled = tool_names(choice)
      removed = tool_names(previous) -- enabled

      with :allow <- check(policy, :disable_tools, removed),
           do: check(policy, :enable_tools, enabled)
    end

    defp tool_names(%{enabled: false}), do: []

    defp tool_names(%{settings: settings}) do
      names = if settings["input"], do: Actions.names(), else: Actions.names() -- ["browser_act"]
      if settings["render"], do: names ++ ["web_fetch_render"], else: names
    end

    defp check(_policy, _action, []), do: :allow
    defp check(policy, action, names), do: Conversation.command_decision(policy, {action, names})

    defp edit(state, _, :submit), do: put_in(state.modal, BrowserForm.accept(state.modal))

    defp edit(state, %Key{code: "u", modifiers: ["ctrl"]}, _) do
      :ok = ExRatatui.text_input_set_value(state.modal.edit.input, "")
      put_in(state.modal.notice, nil)
    end

    defp edit(state, %Key{code: code, modifiers: mods}, _) when mods in [[], ["shift"]] do
      input = state.modal.edit.input

      if code in ~w(left right delete home end backspace) or
           (String.length(code) == 1 and room?(input, code)) do
        :ok = ExRatatui.text_input_handle_key(input, code)
      end

      put_in(state.modal.notice, nil)
    end

    defp edit(state, _, _), do: state

    @doc false
    @spec paste(event :: ExRatatui.Event.Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(
          %ExRatatui.Event.Paste{content: content},
          %{modal: %{edit: %{input: input}}} = state
        ) do
      if room?(input, content) do
        text = String.replace(content, ~r/[\x00-\x1F\x7F]/, " ")
        :ok = ExRatatui.text_input_insert_str(input, text)
        {:noreply, put_in(state.modal.notice, nil)}
      else
        {:noreply, put_in(state.modal.notice, "Paste too long. Enter up to 16 exact origins.")}
      end
    end

    def paste(_, state), do: {:noreply, state}

    defp room?(input, text),
      do: byte_size(text) + byte_size(ExRatatui.text_input_get_value(input)) <= 16 * 2050

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(_, %{modal: %{token: token, edit: edit}} = state)
        when not is_nil(token) or not is_nil(edit),
        do: {:noreply, state}

    def mouse(%Mouse{kind: "scroll_up"}, state), do: {:noreply, move(state, -1)}
    def mouse(%Mouse{kind: "scroll_down"}, state), do: {:noreply, move(state, 1)}

    def mouse(%Mouse{kind: "down", button: "left"} = event, state) do
      g = View.geometry(state.modal, Screen.panes(state))

      next =
        cond do
          not View.usable?(g) ->
            state

          Takeover.inside?(event, g.list) ->
            choose(put_in(state.modal.index, event.y - g.list.y + g.start))

          Takeover.inside?(event, g.apply) ->
            apply_choice(state, false)

          Takeover.inside?(event, g.save) ->
            apply_choice(state, true)

          true ->
            state
        end

      {:noreply, next}
    end

    def mouse(_, state), do: {:noreply, state}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    defdelegate render(state, panes), to: View
  end
end
