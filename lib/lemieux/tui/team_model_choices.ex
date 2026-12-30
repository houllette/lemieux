if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TeamModelChoices do
    @moduledoc "Shared model choices for the team command and the Tasks panel."

    alias Lemieux.Conversation
    alias Lemieux.Conversation.Command
    alias Lemieux.TUI.Choices

    @type target :: :lead | :model
    @modes [
      %{value: "auto", search: "auto", label: "auto · use the role profile or the lead model"},
      %{value: "lead", search: "lead", label: "lead · follow the lead model for every role"}
    ]

    @doc "Checks the mounted command and host policy without contacting a session."
    @spec available?(state :: map(), target :: target()) :: boolean()
    def available?(state, target) do
      policy = Map.get_lazy(state, :command_policy, fn -> Choices.command_policy(state) end)

      Command.find(state.conversation.commands, "team") == Command.Team and
        not Enum.any?(state.tool_choices.statuses, &match?(%{name: "team", enabled?: false}, &1)) and
        allowed?(policy, {:team, :status, nil}) and
        Enum.any?(choices(state.catalog, target), &allowed?(policy, action(target, &1.value)))
    end

    @doc "Matches full model specs, preserving the provider and any nested route or tag."
    @spec matches(
            catalog :: map(),
            target :: target(),
            query :: String.t(),
            policy :: Conversation.command_policy()
          ) :: [map()]
    def matches(catalog, target, query, policy) do
      if allowed?(policy, {:team, :status, nil}) do
        catalog
        |> choices(target)
        |> search(String.trim(query))
        |> Enum.filter(&allowed?(policy, action(target, &1.value)))
      else
        []
      end
    end

    defp choices(catalog, :lead), do: catalog.team_model_choices
    defp choices(catalog, :model), do: @modes ++ choices(catalog, :lead)

    # An exact spec wins even if a gateway offers it as part of another
    # name. Filter permissions afterwards so denying the exact target
    # cannot turn Enter into a change to a different provider.
    defp search(choices, ""), do: choices

    defp search(choices, query) do
      lower = String.downcase(query)
      matches = Enum.filter(choices, &String.contains?(&1.search, lower))

      exact = Enum.filter(matches, &(&1.search == lower))

      case Enum.find(exact, &(&1.value == query)) do
        nil -> if exact == [], do: matches, else: exact
        choice -> [choice]
      end
    end

    defp action(:lead, spec), do: {:set_model, spec}
    defp action(:model, spec), do: {:team, :model, spec}
    defp allowed?(policy, action), do: Conversation.command_decision(policy, action) == :allow
  end
end
