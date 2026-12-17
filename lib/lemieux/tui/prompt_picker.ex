if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.PromptPicker do
    @moduledoc """
    Browses the connected MCP servers' prompts. Opening the panel owns the
    keyboard while the list loads, so Escape can dismiss even a slow lookup.
    A reply belongs to that opening and that session alone.

    Enter edits the composer. Only a subsequent submission resolves the
    prompt and sends its text, through the usual command and policy checks.
    """

    alias ExRatatui.Style
    alias ExRatatui.Text.{Line, Span}
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.Conversation.Command.Prompts
    alias Lemieux.Conversation.Dispatch
    alias Lemieux.Tool.Escapes
    alias Lemieux.TUI
    alias Lemieux.TUI.{Composer, Editor, Keys, Modal, Responsive, Screen, Takeover, Width}

    @page_size 9
    @details 5

    @doc false
    @spec open(state :: TUI.t(), host :: Dispatch.t()) :: TUI.t()
    def open(state, host) do
      session = state.session
      token = make_ref()

      picker = %{
        kind: :prompt_picker,
        session: session,
        token: token,
        notice: "Loading MCP prompts…",
        choices: [],
        query: "",
        matches: {},
        index: 0
      }

      Dispatch.run(%{state | modal: picker}, host, fn ->
        {:prompt_picker_result, session, token, Prompts.list(session)}
      end)
    end

    @doc false
    @spec loaded(state :: TUI.t(), session :: pid(), token :: reference(), result :: term()) ::
            TUI.t()
    def loaded(
          %{session: session, modal: %{kind: :prompt_picker, session: session, token: token}} =
            state,
          session,
          token,
          result
        )
        when is_reference(token) do
      state = put_in(state.modal.token, nil)

      case result do
        {:ok, []} ->
          put_in(state.modal.notice, "No connected MCP server offers prompts")

        {:error, reason} ->
          put_in(state.modal.notice, "Could not list MCP prompts · " <> clean(reason))

        {:ok, prompts} ->
          choices = Enum.map(prompts, &choice/1)
          picker = %{state.modal | choices: choices, notice: nil}
          filter(%{state | modal: picker}, "")
      end
    end

    def loaded(state, _session, _token, _result), do: state

    defp choice(prompt) do
      {required, optional} =
        Enum.split_with(prompt.arguments, &(&1["required"] == true or &1[:required] == true))

      description = clean(prompt.description)
      required = names(required)
      optional = names(optional)

      %{
        command: "/" <> prompt.command,
        description: description,
        required: required,
        optional: optional,
        search: String.downcase("#{prompt.command} #{description} #{required} #{optional}")
      }
    end

    defp names(arguments), do: Enum.map_join(arguments, ", ", &clean(&1["name"] || &1[:name]))

    defp clean(text) when is_binary(text) do
      text
      |> Escapes.strip()
      |> String.replace(~r/[\s\p{Cc}]+/u, " ")
      |> String.trim()
      |> String.slice(0, 512)
    end

    defp clean(_other), do: ""

    @doc false
    @spec key(event :: ExRatatui.Event.Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(event, state) do
      state =
        case Keys.action(state.status.keys, event) do
          action when action in [:dismiss, :interrupt] -> Modal.close(state)
          :submit -> choose(state)
          :previous -> move(state, -1)
          :next -> move(state, 1)
          _other -> edit(event.code, event.modifiers, state)
        end

      {:noreply, state}
    end

    defp edit("page_up", _, state), do: move(state, -page_size(state))
    defp edit("page_down", _, state), do: move(state, page_size(state))
    defp edit("home", _, state), do: move(state, -state.modal.index)
    defp edit("end", _, state), do: move(state, tuple_size(state.modal.matches))

    defp edit("backspace", _, state),
      do: filter(state, String.slice(state.modal.query, 0..-2//1))

    defp edit(code, modifiers, state) do
      if modifiers in [[], ["shift"]] and String.length(code) == 1,
        do: filter(state, state.modal.query <> code),
        else: state
    end

    @doc false
    @spec paste(event :: ExRatatui.Event.Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(event, state),
      do: {:noreply, filter(state, state.modal.query <> clean(event.content))}

    defp filter(%{modal: %{choices: []}} = state, _query), do: state

    defp filter(state, query) do
      query = String.slice(query, 0, 100)
      needle = String.downcase(query)

      matches =
        state.modal.choices
        |> Enum.filter(&String.contains?(&1.search, needle))
        |> List.to_tuple()

      put_in(state.modal, %{state.modal | query: query, matches: matches, index: 0})
    end

    defp move(state, by) do
      last = tuple_size(state.modal.matches) - 1
      put_in(state.modal.index, max(0, min(last, state.modal.index + by)))
    end

    defp choose(%{modal: %{matches: {}}} = state), do: state

    defp choose(%{session: session, modal: %{session: session} = picker} = state) do
      row = elem(picker.matches, picker.index)
      :ok = Editor.replace(state.input, row.command <> " ")
      state |> Modal.close() |> Composer.edited() |> Composer.reveal_cursor()
    end

    defp choose(state), do: Modal.close(state)

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    def render(%{modal: picker} = state, panes) do
      area = area(picker, panes)

      body = %{
        area
        | x: area.x + 1,
          y: area.y + 1,
          width: max(area.width - 2, 0),
          height: max(area.height - 2, 0)
      }

      theme = Screen.theme(state)

      text =
        picker
        |> lines(body)
        |> Enum.take(body.height)
        |> Enum.map(&line(&1, body.width, theme))

      Takeover.frame(area, " MCP prompts ") ++ [{%Paragraph{text: text}, body}]
    end

    defp area(%{choices: []}, panes), do: Takeover.area(panes, 4)

    defp area(picker, panes),
      do: Takeover.area(panes, min(max(tuple_size(picker.matches), 1), @page_size) + @details + 2)

    defp page_size(state),
      do: max(area(state.modal, Screen.panes(state)).height - 2 - @details, 1)

    defp lines(%{notice: notice}, _) when is_binary(notice), do: [notice, "Esc close"]

    defp lines(%{matches: {}} = picker, _),
      do: ["No matching prompts", search(picker), "Esc close"]

    defp lines(picker, %{height: height, width: width}) do
      count = tuple_size(picker.matches)
      shown = min(max(height - @details, 1), count)
      start = max(0, picker.index - shown + 1)
      selection = elem(picker.matches, picker.index)

      rows =
        for i <- start..(start + shown - 1) do
          row = elem(picker.matches, i)
          {row, i == picker.index}
        end

      footer =
        "#{picker.index + 1}/#{count} · Enter insert · Esc close · ↑↓ move · PgUp/PgDn page"

      # The selected description gets the full width when it was cut in
      # the list. Otherwise leave one row between the choices and arguments.
      extra =
        if byte_size(selection.command) + 7 + Width.of(selection.description) > width,
          do: selection.description,
          else: ""

      details = [
        extra,
        label("Required", selection.required),
        label("Optional", selection.optional)
      ]

      footer = if width < 43, do: "Enter insert · Esc close", else: footer
      rows ++ Enum.take(details, -max(height - shown - 2, 0)) ++ [search(picker), footer]
    end

    defp line({row, selected?}, width, theme) do
      # MCP.prompt_command/2 returns an ASCII identifier. Keep the end,
      # where commands on the same server usually differ, on narrow screens.
      available = max(width - 2, 0)

      command =
        if byte_size(row.command) > available and available > 1,
          do: "…" <> String.slice(row.command, 1 - available, available - 1),
          else: Responsive.fit(row.command, available)

      rest = width - 2 - Width.of(command)

      suffix =
        if row.description != "" and rest > 5,
          do: "  ·  " <> Responsive.fit(row.description, rest - 5),
          else: ""

      name = if selected?, do: "› " <> command, else: "  " <> command

      %Line{
        style: %Style{bg: if(selected?, do: theme.blocks.code_bg)},
        spans: [
          %Span{
            content: Responsive.fit(name, width),
            style: %Style{fg: if(selected?, do: theme.voices.you, else: theme.text.plain)}
          },
          %Span{content: suffix, style: %Style{fg: theme.text.muted}}
        ]
      }
    end

    defp line(text, width, _theme),
      do: %Line{spans: [%Span{content: Responsive.fit(text, width)}]}

    defp label(kind, ""), do: kind <> "  —"
    defp label(kind, names), do: kind <> "  " <> names
    defp search(picker), do: "Filter  #{picker.query}▏"
  end
end
