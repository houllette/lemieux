if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TaskModels do
    @moduledoc "Model selection inside Tasks, independent of the composer's draft and cursor."

    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias ExRatatui.Layout.Rect
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.CLI.Teams
    alias Lemieux.Session
    alias Lemieux.TUI

    alias Lemieux.TUI.{
      Choices,
      ModelPicker,
      Responsive,
      Screen,
      Takeover,
      TaskPanel,
      TeamModelChoices,
      WizardStyle
    }

    alias Lemieux.TUI.TaskPanel.View
    alias Lemieux.TUI.Wizard.Input
    alias Lemieux.TUI.Wizard.View, as: Controls

    @buttons [{:lead, "[m Lead model]"}, {:model, "[n New teammates]"}]
    @shown 8

    @doc false
    @spec buttons(state :: TUI.t()) :: [{atom(), String.t()}]
    def buttons(state) do
      if is_pid(state.session) and is_nil(state.resume.down) and
           not TUI.TeamLaunch.ordinary?(state) and
           TaskPanel.decision(state, :open) == :allow do
        Enum.filter(@buttons, fn {target, _} -> TeamModelChoices.available?(state, target) end)
      else
        []
      end
    end

    # Fetch only in the panel's existing background worker. This also
    # catches changes made while Tasks was closed, including late replies.
    @doc false
    @spec snapshot(result :: tuple(), session :: pid(), enabled? :: boolean()) :: tuple()
    def snapshot({:ok, view} = result, session, true) do
      {:ok, Map.put(view, :team_models, Teams.models(session))}
    catch
      :exit, _ -> result
    end

    def snapshot(result, _, _), do: result

    @doc false
    @spec sync(state :: TUI.t(), result :: tuple()) :: TUI.t()
    def sync(state, {:ok, %{team_models: models}}) do
      state = put_in(state.session_view[:team_models], models)

      # A quick shortcut can beat the first snapshot. Bind that opening
      # once, without ever retargeting a selection when later replies arrive.
      case state.modal do
        %{form: %{kind: :team_model, current: nil, target: target}} ->
          put_in(state.modal.form.current, current(models, target))

        _ ->
          state
      end
    end

    def sync(state, _), do: state

    @doc false
    @spec open(state :: TUI.t(), target :: TeamModelChoices.target()) :: TUI.t()
    def open(state, target) do
      if Keyword.has_key?(buttons(state), target) do
        models =
          state.session_view[:team_models] || %{lead: state.conversation.model, member: nil}

        current = current(models, target)
        picker = ModelPicker.filter(state, target, current, "")

        form = %{
          kind: :team_model,
          session: state.session,
          target: target,
          current: current,
          query: picker.query,
          choices: picker.choices,
          index: picker.index
        }

        put_in(state.modal, %{state.modal | form: form, notice: nil})
      else
        state
      end
    end

    defp current(models, :lead), do: models.lead
    defp current(models, :model), do: models.member

    defp matches(state, target, query),
      do: TeamModelChoices.matches(state.catalog, target, query, Choices.command_policy(state))

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t(), operation :: function()) :: {:noreply, TUI.t()}
    def key(%Key{code: code, modifiers: mods} = event, state, operation) do
      next =
        case Input.action(event, state) do
          :cancel ->
            back(state)

          :enter ->
            choose(state, operation)

          :up ->
            move(state, -1)

          :down ->
            move(state, 1)

          :page_up ->
            move(state, -page_size(state))

          :page_down ->
            move(state, page_size(state))

          :edit ->
            typed(state, code, mods)

          _ ->
            state
        end

      {:noreply, next}
    end

    defp page_size(state), do: max(geometry(Screen.panes(state)).list.height, 1)

    defp typed(state, "backspace", _),
      do: filter(state, String.slice(state.modal.form.query, 0..-2//1))

    defp typed(state, code, mods) do
      if mods in [[], ["shift"]] and String.length(code) == 1,
        do: filter(state, state.modal.form.query <> code),
        else: state
    end

    defp back(state), do: put_in(state.modal, %{state.modal | form: nil, notice: nil})

    @doc false
    @spec paste(event :: Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(%Paste{content: text}, state),
      do: {:noreply, filter(state, state.modal.form.query <> String.trim(text))}

    defp filter(state, query) do
      form = state.modal.form
      form = Map.merge(form, ModelPicker.filter(state, form.target, form.current, query))
      put_in(state.modal, %{state.modal | form: form, notice: nil})
    end

    defp move(state, by) do
      form = state.modal.form
      index = ModelPicker.move(form.index, length(form.choices), by)
      put_in(state.modal.form.index, index)
    end

    defp choose(%{modal: %{operation: token}} = state, _) when not is_nil(token), do: state
    defp choose(%{modal: %{form: %{index: nil}}} = state, _), do: state
    defp choose(%{modal: %{form: %{current: nil}}} = state, _), do: state
    defp choose(%{modal: %{form: %{choices: []}}} = state, _), do: state

    defp choose(state, operation) do
      form = state.modal.form
      choice = Enum.at(form.choices, form.index)

      # The catalog can change between highlighting a row and Enter.
      # Validate its exact ID again, never the row now at that position.
      cond do
        state.conversation.busy? ->
          put_in(state.modal.notice, View.describe({:model, :busy}))

        form.session != state.session or not Keyword.has_key?(buttons(state), form.target) ->
          put_in(state.modal.notice, "Model selection is unavailable.")

        not Enum.any?(matches(state, form.target, choice.value), &(&1.value == choice.value)) ->
          put_in(state.modal.notice, View.describe({:model, :model_unavailable}))

        not usable?(geometry(Screen.panes(state))) ->
          state

        choice.value == form.current ->
          back(state)

        true ->
          %{session: session, target: target, current: original} = form
          discovered = state.catalog.discovered
          work = fn -> select(session, target, original, choice.value, discovered) end
          operation.(state, work, "#{title(target)} · #{choice.value}")
      end
    end

    # The usual model command opens the effort menu in the composer.
    # Leave that editor alone here. The session emits its normal model event.
    defp select(session, target, original, value, discovered) do
      with true <- current(Teams.models(session), target) == original,
           :ok <- change(session, target, value, discovered) do
        :ok
      else
        false -> {:error, {:model, :stale_model}}
        {:error, cause} -> {:error, {:model, cause}}
      end
    catch
      :exit, _ -> {:error, :session_unavailable}
    end

    defp change(session, :model, value, discovered),
      do: Teams.select_model(session, value, discovered)

    defp change(session, :lead, value, _) do
      case Session.set_model(session, value) do
        {:ok, _} -> :ok
        {:error, :busy} -> {:error, :busy}
        {:error, _} -> {:error, :model_unavailable}
      end
    end

    @doc false
    @spec area(panes :: map()) :: Rect.t()
    def area(panes), do: Controls.tray(panes, @shown + 5, 6)

    defp geometry(panes) do
      inner = panes |> area() |> Takeover.tray_inner()
      list = Takeover.rows(inner, 2, max(inner.height - 3, 0))
      %{inner: inner, list: list}
    end

    defp usable?(g), do: g.list.height > 0 and g.list.width >= 22

    defp rows(form, g, look), do: ModelPicker.rows(form.choices, form.index, g.list, look)

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: "down", button: "left"} = event, state) do
      g = geometry(Screen.panes(state))
      items = rows(state.modal.form, g, WizardStyle.for_state(state))

      case Controls.hit(items, event) do
        {:option, index} -> {:noreply, put_in(state.modal.form.index, index)}
        _ -> {:noreply, state}
      end
    end

    def mouse(%Mouse{kind: "scroll_up"}, state), do: {:noreply, move(state, -1)}
    def mouse(%Mouse{kind: "scroll_down"}, state), do: {:noreply, move(state, 1)}
    def mouse(_, state), do: {:noreply, state}

    defp title(:lead), do: "Lead model"
    defp title(:model), do: "New teammates"

    defp footer(%{modal: %{operation: token}}, look) when not is_nil(token),
      do: {"Changing model…", look.activity}

    defp footer(%{conversation: %{busy?: true}}, look),
      do: {View.describe({:model, :busy}), look.warning}

    defp footer(%{modal: %{notice: notice}}, look) when is_binary(notice),
      do: {notice, look.error}

    defp footer(state, look),
      do: {"↑↓ Choose · #{Input.submit_label(state)} apply · Esc back", look.hint}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), Rect.t()}]
    def render(state, panes) do
      form = state.modal.form
      g = geometry(panes)
      look = WizardStyle.for_state(state)
      width = g.inner.width

      heading =
        if form.target == :model,
          do: "New teammates · existing members keep their models",
          else: "Lead model"

      items =
        if usable?(g) do
          current =
            WizardStyle.field(
              "Current · ",
              form.current || "loading…",
              width,
              look.prompt,
              look.answer
            )

          search = ModelPicker.search(form.query, width, look)
          {message, style} = footer(state, look)
          status = %Paragraph{text: Responsive.fit(message, width), style: style}

          [
            {nil, current, Takeover.rows(g.inner, 0, 1)},
            {nil, search, Takeover.rows(g.inner, 1, 1)},
            {nil, status, Takeover.rows(g.inner, g.inner.height - 1, 1)}
          ] ++ rows(form, g, look)
        else
          [{nil, %Paragraph{text: "Enlarge window · Esc back", style: look.warning}, g.inner}]
        end

      Controls.render(area(panes), " #{heading} ", look, items)
    end
  end
end
