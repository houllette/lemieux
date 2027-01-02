if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.WizardStyle do
    @moduledoc """
    Shared visual roles for questions, setup forms and review screens.

    Reuse the theme's semantic colours so existing custom palettes still work.
    When /color takes the usual answer colour, answers move to the question
    colour and prompts to the activity colour. The cursor, tab underline and
    bold actions also distinguish the current choice on a monochrome screen.
    """

    alias ExRatatui.Style
    alias ExRatatui.Text.{Line, Span}
    alias ExRatatui.Widgets.{Block, Paragraph, Tabs}
    alias Lemieux.TUI
    alias Lemieux.TUI.{Responsive, Screen, Theme}

    @type t :: %{atom() => Style.t()}

    @doc "Use the screen's current theme and any accent chosen with `/color`."
    @spec for_state(state :: TUI.t()) :: t()
    def for_state(state), do: new(Screen.theme(state), Screen.accent(state))

    @doc "Build the styles for one form from a theme and its effective accent."
    @spec new(theme :: Theme.t(), accent :: Theme.colour()) :: t()
    def new(theme, accent) do
      answer = if theme.children.ok == accent, do: theme.voices.question, else: theme.children.ok
      question = theme.voices.question
      prompt = if question in [accent, answer], do: theme.voices.activity, else: question

      %{
        focus: bold(accent),
        prompt: bold(prompt),
        answer: %Style{fg: answer},
        primary: bold(answer),
        text: %Style{fg: theme.text.plain},
        hint: %Style{fg: theme.text.muted},
        border: %Style{fg: theme.text.gutter},
        activity: %Style{fg: theme.voices.activity},
        warning: bold(theme.voices.notice),
        error: bold(theme.text.error)
      }
    end

    @doc "Keep the same focus weight on compact lists and form controls."
    @spec bold(colour :: Theme.colour()) :: Style.t()
    def bold(colour), do: %Style{fg: colour, modifiers: [:bold]}

    @doc "Frame a panel or editor with a subdued border and a separate title colour."
    @spec block(title :: String.t(), look :: t()) :: Block.t()
    def block(title, look) do
      %Block{
        title: title,
        borders: [:all],
        border_type: :rounded,
        border_style: look.border,
        title_style: look.activity
      }
    end

    @doc "Mark answered questions, underline the current tab and append the review tab."
    @spec tabs(flow :: map(), labels :: [String.t()], look :: t()) :: Tabs.t()
    def tabs(flow, labels, look) do
      selected = if flow.review?, do: length(flow.questions), else: flow.index

      titles =
        Enum.zip(flow.questions, labels)
        |> Enum.with_index()
        |> Enum.map(fn {{question, label}, index} ->
          if index != selected and Map.has_key?(flow.answers, question.id),
            do: Span.new(label, style: look.answer),
            else: label
        end)

      %Tabs{
        titles: titles ++ ["Review"],
        selected: selected,
        style: look.hint,
        highlight_style: %{look.focus | modifiers: [:bold, :underlined]},
        divider: "│"
      }
    end

    @doc "Distinguish the selected item with both a marker and a heavier weight."
    @spec selection(selected? :: boolean(), look :: t()) :: {String.t(), Style.t()}
    def selection(true, look), do: {"› ", look.focus}
    def selection(false, look), do: {"  ", look.text}

    @doc "Highlight a model or mode while keeping its explanation in the hint colour."
    @spec choice(item :: map(), selected? :: boolean(), width :: integer(), look :: t()) ::
            Paragraph.t()
    def choice(item, selected?, width, look) do
      {marker, style} = selection(selected?, look)

      case item[:description] do
        nil -> %Paragraph{text: Responsive.fit(marker <> item.label, width), style: style}
        detail -> field(marker <> item.label, " · " <> detail, width, style, look.hint)
      end
    end

    @doc "Fit the entire row in terminal cells before separating the label and value."
    @spec field(
            label :: String.t(),
            value :: String.t(),
            width :: integer(),
            label_style :: Style.t(),
            value_style :: Style.t()
          ) :: Paragraph.t()
    def field(label, value, width, label_style, value_style) do
      {left, right} = String.split_at(Responsive.fit(label <> value, width), String.length(label))
      line = Line.new([Span.new(left, style: label_style), Span.new(right, style: value_style)])
      %Paragraph{text: [line]}
    end
  end
end
