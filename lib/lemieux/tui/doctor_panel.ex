if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.DoctorPanel do
    @moduledoc "Diagnostics ordered by severity, with links into the available local controls."

    alias Lemieux.Conversation.{Command, Dispatch, Doctor}
    alias Lemieux.TUI
    alias Lemieux.TUI.{Composer, Reports, Screen}

    @links %{
      "key" => Command.Provider,
      "model" => Command.Model,
      "permissions" => Command.Permissions,
      "tools" => Command.Tools,
      "mcp" => Command.MCP,
      "context" => Command.Context,
      "extensions" => Command.Status
    }

    @doc false
    @spec open(state :: TUI.t(), host :: Dispatch.t()) :: TUI.t()
    def open(state, host) do
      links = Map.new(Composer.command_definitions(state), &{&1.module, "/" <> &1.name})
      Reports.read(state, "Doctor", fn -> report(Doctor.gather(host), links) end)
    end

    @doc false
    @spec report(facts :: Doctor.facts(), links :: map()) :: Reports.result()
    def report(facts, links) do
      checks =
        facts
        |> Doctor.rows()
        |> Enum.sort_by(&priority(&1.level))
        |> Enum.map(&check(&1, links))

      {:panel, [{"Checks", checks}, Reports.text(Doctor.format(facts))]}
    end

    defp priority(:error), do: 0
    defp priority(:warning), do: 1
    defp priority(:info), do: 2

    defp check(row, links) do
      title = title(row.label)
      value = Screen.printable(row.value)
      {role, marker} = style(row.level)
      parts = [{role, marker <> title}, {:text, value}]

      item = %{
        label: marker <> title,
        aliases: [row.label],
        summary: value,
        role: role,
        detail: parts,
        search: Atom.to_string(row.level)
      }

      with {:ok, name} <- Map.fetch(@links, row.label),
           {:ok, fill} <- Map.fetch(links, name) do
        %{item | detail: parts ++ [{:hint, "Fill #{fill} in the composer"}]}
        |> Map.put(:fill, fill)
      else
        :error -> item
      end
    end

    defp title("rg"), do: "rg"
    defp title("mcp"), do: "MCP"
    defp title(label), do: String.capitalize(label)

    defp style(:warning), do: {:warning, "! "}
    defp style(:error), do: {:error, "× "}
    defp style(:info), do: {:prompt, ""}
  end
end
