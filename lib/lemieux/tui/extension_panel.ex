if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.ExtensionPanel do
    @moduledoc "Read extension status and discover the local actions provided by this session."

    alias Lemieux.{Contribution, Session, TUI}
    alias Lemieux.TUI.{CommandResult, Reports, Screen}

    @doc "Load extension status and the actions permitted by this session's policy."
    @spec open(state :: TUI.t()) :: TUI.t()
    def open(%{session: nil} = state),
      do: CommandResult.put(state, "Extensions", "No session is running", tone: :warning)

    def open(%{session: session} = state),
      do:
        Reports.read(state, "Extensions", fn ->
          report(Session.extension_overview(session))
        end)

    defp report(%{statuses: []}),
      do: {:rows, [CommandResult.row("Extensions", Contribution.format([]))]}

    defp report(%{statuses: statuses, commands: available}) do
      rows = statuses |> Enum.map(&entry/1) |> Enum.sort_by(&rank(&1.role))

      commands =
        available
        |> Enum.sort_by(fn {_, _, kind} -> kind == :cancel end)
        |> Enum.map(&action/1)

      {:panel,
       [{"Status", rows}, {"Actions", commands}, Reports.text(Contribution.format(statuses))]}
    end

    defp entry(status) do
      name = status["namespace"]
      state = status["state"]
      style = role(state)
      message = Screen.printable(status["message"] || "")

      parts = [
        {style, "#{name} · #{String.capitalize(state)}"},
        if(status["badge"], do: {:field, "Badge", Screen.printable(status["badge"])}),
        if(status["pending"], do: {:field, "Pending", to_string(status["pending"])}),
        {:text, message}
      ]

      %{
        label: name,
        summary: state,
        role: style,
        search: message,
        detail: Enum.reject(parts, &is_nil/1)
      }
    end

    defp role("ready"), do: :answer
    defp role("error"), do: :error
    defp role(_), do: :warning
    defp rank(:error), do: 0
    defp rank(:warning), do: 1
    defp rank(_), do: 2

    defp action({namespace, name, kind}) do
      cancel? = kind == :cancel
      verb = if cancel?, do: "May change local state", else: "Inspect local state"
      line = "/status #{namespace} #{name}"

      %{
        label: namespace <> " " <> name,
        summary: verb,
        detail: [
          {if(cancel?, do: :warning, else: :prompt), verb},
          {:raw, line},
          {:hint, "Fill the command to review it or add arguments before running it."}
        ],
        requires: {:extension_command, namespace, name, ""},
        fill: line
      }
    end
  end
end
