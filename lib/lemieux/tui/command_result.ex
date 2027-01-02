if Code.ensure_loaded?(ExRatatui.Text.Line) do
  defmodule Lemieux.TUI.CommandResult do
    @moduledoc """
    A short answer to a command. Keep labels, values and hints separate until
    the viewport is known. A resized or recoloured screen can then reflow the
    same answer, and neither the presentation nor its hint becomes chat input.
    """

    alias ExRatatui.Style
    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.{Screen, Theme, Transcript, Width}

    @type result :: %{
            label: String.t(),
            value: String.t(),
            tone: :normal | :warning,
            fields: [{String.t(), String.t()}],
            hint: String.t() | nil
          }

    @doc "Append a local answer with optional fields, a hint and a warning tone."
    @spec put(state :: map(), label :: String.t(), value :: String.t(), opts :: keyword()) ::
            map()
    def put(state, label, value, opts \\ []),
      do: Transcript.append_rows(state, [row(label, value, opts)])

    @doc "Build a printable command row for one answer or a group of related results."
    @spec row(label :: String.t(), value :: String.t(), opts :: keyword()) :: {:command, result()}
    def row(label, value, opts \\ []) do
      fields =
        for {key, text} <- Keyword.get(opts, :fields, []),
            do: {Screen.printable(key), Screen.printable_lines(text)}

      hint = Keyword.get(opts, :hint)

      {:command,
       %{
         label: Screen.printable(label),
         value: Screen.printable_lines(value),
         tone: Keyword.get(opts, :tone, :normal),
         fields: fields,
         hint: hint && Screen.printable_lines(hint)
       }}
    end

    @doc "Align the fields at the current cell width, stacking wide labels above values."
    @spec lines(result :: result(), width :: pos_integer(), theme :: Theme.t()) :: [
            ExRatatui.Text.Line.t()
          ]
    def lines(result, width, theme) do
      label = if result.tone == :warning, do: "! " <> result.label, else: result.label
      colour = if result.tone == :warning, do: theme.voices.alert, else: theme.accent
      title = %Style{fg: colour, modifiers: [:bold]}
      sub = %Style{fg: theme.voices.activity}
      muted = %Style{fg: theme.text.muted}
      fields = [{label, result.value} | result.fields]
      column = fields |> Enum.map(fn {key, _} -> Width.of(key) end) |> Enum.max()
      # A hanging label should not consume most of a small screen on
      # multi-line results such as /agent-memory status.
      stacked? = width - column < 18 or (column + 2) * 3 > width

      body =
        fields
        |> Enum.with_index()
        |> Enum.flat_map(fn {{key, text}, index} ->
          look = if index == 0, do: title, else: sub
          field(key, look, text, if(stacked?, do: nil, else: column), width)
        end)

      case result.hint do
        nil -> body
        hint -> body ++ Wrap.hanging([{hint, muted}], {"  ", muted}, {"  ", muted}, width)
      end
    end

    defp field(key, look, text, nil, width),
      do: Wrap.wrap([{key, look}], width) ++ Wrap.field({"", look}, {text, %Style{}}, width)

    defp field(key, look, text, column, width) do
      pad = String.duplicate(" ", column - Width.of(key) + 2)
      Wrap.field({key <> pad, look}, {text, %Style{}}, width)
    end
  end
end
