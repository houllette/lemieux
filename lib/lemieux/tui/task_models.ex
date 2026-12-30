if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TaskModels do
    @moduledoc "Model selection inside Tasks, independent of the composer's draft and cursor."

    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.CLI.Teams
    alias Lemieux.Session
    alias Lemieux.TUI
    alias Lemieux.TUI.{Choices, Responsive, Screen, Takeover, TaskPanel, TeamModelChoices}
    alias Lemieux.TUI.TaskPanel.View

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
        choices = matches(state, target, "")
        index = Enum.find_index(choices, &(&1.value == current))

        form = %{
          kind: :team_model,
          session: state.session,
          target: target,
          current: current,
          query: "",
          choices: choices,
          index: index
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
    def key(%Key{code: "esc"}, state, _operation), do: {:noreply, back(state)}

    def key(%Key{code: "enter", kind: "press", modifiers: []}, state, operation),
      do: {:noreply, choose(state, operation)}

    def key(%Key{code: code, modifiers: mods}, state, _operation) do
      next =
        case code do
          "up" -> move(state, -1)
          "down" -> move(state, 1)
          "page_up" -> move(state, -@shown)
          "page_down" -> move(state, @shown)
          "backspace" -> filter(state, String.slice(state.modal.form.query, 0..-2//1))
          _ -> typed(state, code, mods)
        end

      {:noreply, next}
    end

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
      query = query |> String.slice(0, 256) |> String.replace(~r/[\p{C}]/u, " ")
      choices = matches(state, form.target, query)

      index =
        if String.trim(query) == "",
          do: Enum.find_index(choices, &(&1.value == form.current)),
          else: 0

      form = %{form | choices: choices, index: index, query: query}
      put_in(state.modal, %{state.modal | form: form, notice: nil})
    end

    defp move(state, by) do
      form = state.modal.form
      index = min(max((form.index || -1) + by, 0), max(length(form.choices) - 1, 0))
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

        geometry(form, Screen.panes(state)).rows == [] ->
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
    def area(panes) do
      tray = Takeover.tray(panes, @shown + 5)
      if tray.height >= 6, do: tray, else: Takeover.area(panes, @shown + 5)
    end

    defp geometry(form, panes) do
      inner = panes |> area() |> Takeover.tray_inner()
      shown = max(inner.height - 3, 0)
      offset = max((form.index || 0) - shown + 1, 0)
      rows = form.choices |> Enum.slice(offset, shown) |> Enum.with_index(offset)
      list = Takeover.rows(inner, 2, shown)
      %{inner: inner, rows: rows, list: list, offset: offset}
    end

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: "down", button: "left"} = event, state) do
      g = geometry(state.modal.form, Screen.panes(state))
      index = event.y - g.list.y

      if Takeover.inside?(event, g.list) and index < length(g.rows),
        do: {:noreply, put_in(state.modal.form.index, g.offset + index)},
        else: {:noreply, state}
    end

    def mouse(%Mouse{kind: "scroll_up"}, state), do: {:noreply, move(state, -1)}
    def mouse(%Mouse{kind: "scroll_down"}, state), do: {:noreply, move(state, 1)}
    def mouse(_, state), do: {:noreply, state}

    defp title(:lead), do: "Lead model"
    defp title(:model), do: "New teammates"

    defp footer(%{modal: %{operation: token}}) when not is_nil(token), do: "Changing model…"
    defp footer(%{conversation: %{busy?: true}}), do: View.describe({:model, :busy})
    defp footer(%{modal: %{notice: notice}}) when is_binary(notice), do: notice
    defp footer(_), do: "↑↓ Choose · Enter apply · Esc back"

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), Rect.t()}]
    def render(state, panes) do
      form = state.modal.form
      g = geometry(form, panes)
      theme = Screen.theme(state)

      heading =
        if form.target == :model,
          do: "New teammates · existing members keep their models",
          else: "Lead model"

      header = ["Current · #{form.current || "loading…"}", "Search · #{form.query}▏"]
      rows = if form.choices == [], do: [{%{label: "No matching models"}, -1}], else: g.rows

      labels =
        Enum.map(rows, fn {choice, i} ->
          if i == form.index, do: "› " <> choice.label, else: "  " <> choice.label
        end)

      lines = header ++ labels ++ [footer(state)]

      widgets =
        for {text, row} <- Enum.with_index(lines), row < g.inner.height do
          colour = if String.starts_with?(text, "› "), do: theme.voices.you
          label = Responsive.fit(text, g.inner.width)
          {%Paragraph{text: label, style: %Style{fg: colour}}, Takeover.rows(g.inner, row, 1)}
        end

      Takeover.frame(area(panes), " #{heading} ") ++ widgets
    end
  end
end
