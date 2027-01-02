if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.PromptPicker do
    @moduledoc """
    Browses the connected MCP servers' prompts. Opening the panel owns the
    keyboard while the list loads, so Escape can dismiss even a slow lookup.
    A reply belongs to that opening and that session alone.

    Enter edits the composer. Only a subsequent submission resolves the
    prompt and sends its text, through the usual command and policy checks.
    """

    alias Lemieux.Conversation.Command.Prompts
    alias Lemieux.Conversation.Dispatch
    alias Lemieux.Tool.Escapes
    alias Lemieux.TUI
    alias Lemieux.TUI.Inspector

    @title "MCP prompts"

    @doc false
    @spec open(state :: TUI.t(), host :: Dispatch.t()) :: TUI.t()
    def open(state, host) do
      session = state.session
      token = make_ref()

      state = Inspector.waiting(state, @title, "Loading MCP prompts…", token)

      Dispatch.run(state, host, fn ->
        {:prompt_picker_result, session, token, Prompts.list(session)}
      end)
    end

    @doc false
    @spec loaded(state :: TUI.t(), session :: pid(), token :: reference(), result :: term()) ::
            TUI.t()
    def loaded(%{session: session} = state, session, token, result) when is_reference(token) do
      if Inspector.waiting?(state, token),
        do: Inspector.open(state, @title, [{"Prompts", rows(result)}]),
        else: state
    end

    def loaded(state, _session, _token, _result), do: state

    defp rows({:ok, []}), do: notice("No connected MCP server offers prompts")
    defp rows({:error, reason}), do: notice("Could not list MCP prompts · " <> clean(reason))
    defp rows({:ok, prompts}), do: Enum.map(prompts, &choice/1)

    defp notice(text), do: [%{label: @title, summary: text, detail: [{:warning, text}]}]

    defp choice(prompt) do
      {required, optional} =
        Enum.split_with(prompt.arguments, &(&1["required"] == true or &1[:required] == true))

      description = clean(prompt.description)
      required = names(required)
      optional = names(optional)

      command = "/" <> prompt.command

      %{
        label: command,
        tail?: true,
        summary: description,
        search: required <> " " <> optional,
        fill: command <> " ",
        detail: [
          {:focus, command},
          {:text, description},
          {:field, "Required", required},
          {:field, "Optional", optional},
          {:hint, "Fill the composer, then supply name=value arguments before sending."}
        ]
      }
    end

    defp names([]), do: "—"
    defp names(arguments), do: Enum.map_join(arguments, ", ", &clean(&1["name"] || &1[:name]))

    defp clean(text) when is_binary(text) do
      text
      |> Escapes.strip()
      |> String.replace(~r/[\s\p{Cc}]+/u, " ")
      |> String.trim()
      |> String.slice(0, 512)
    end

    defp clean(_other), do: ""
  end
end
