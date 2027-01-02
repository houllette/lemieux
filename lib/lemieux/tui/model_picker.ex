if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.ModelPicker do
    @moduledoc """
    Search and visible rows shared by team setup and live model selection.
    A row holds an exact route ID. Labels and optional descriptions are only
    for display. Each caller decides when to commit a choice and checks policy
    again before applying it.
    """

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.TUI
    alias Lemieux.TUI.{Choices, Responsive, Takeover, TeamModelChoices, Wizard, WizardStyle}

    @doc "Find permitted routes, restoring the current ID on a cleared search."
    @spec filter(
            state :: TUI.t(),
            target :: TeamModelChoices.target(),
            current :: String.t() | nil,
            query :: String.t(),
            limit :: pos_integer() | nil
          ) :: map()
    def filter(state, target, current, query, limit \\ nil) do
      query = query |> String.slice(0, 256) |> String.replace(~r/[\p{C}]/u, " ")

      choices =
        TeamModelChoices.matches(state.catalog, target, query, Choices.command_policy(state))

      choices = if limit, do: Enum.filter(choices, &(byte_size(&1.value) <= limit)), else: choices

      index =
        cond do
          choices == [] -> nil
          String.trim(query) == "" -> Enum.find_index(choices, &(&1.value == current))
          true -> 0
        end

      %{query: query, choices: choices, index: index}
    end

    @doc "Move by visible rows without wrapping around either end of the catalog."
    @spec move(index :: integer() | nil, count :: non_neg_integer(), by :: integer()) ::
            non_neg_integer() | nil
    def move(_, 0, _), do: nil
    def move(index, count, by), do: min(max((index || -1) + by, 0), count - 1)

    @doc "Draw the query independently of any editor in the composer."
    @spec search(query :: String.t(), width :: integer(), look :: WizardStyle.t()) ::
            Paragraph.t()
    def search(query, width, look),
      do: WizardStyle.field("Search · ", query <> "▏", width, look.prompt, look.text)

    @doc "Lay out only the on-screen options, with the same indices for clicks and keys."
    @spec rows(
            choices :: [map()],
            index :: integer() | nil,
            area :: Rect.t(),
            look :: WizardStyle.t()
          ) :: [Wizard.View.item()]
    def rows([], _, area, look) do
      widget = %Paragraph{
        text: Responsive.fit("No matching models", area.width),
        style: look.warning
      }

      [{nil, widget, Takeover.rows(area, 0, 1)}]
    end

    def rows(choices, index, area, look) do
      choices
      |> Wizard.View.visible(index, area.height)
      |> Enum.with_index()
      |> Enum.map(fn {{item, i}, row} ->
        widget = WizardStyle.choice(display(item, area.width), i == index, area.width, look)
        {{:option, i}, widget, Takeover.rows(area, row, 1)}
      end)
    end

    defp display(%{compact: compact, value: id} = item, width) do
      %{item | label: id, description: if(width < 50, do: compact, else: item.description)}
    end

    defp display(item, _), do: item
  end
end
