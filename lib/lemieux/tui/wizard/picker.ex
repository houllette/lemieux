if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Wizard.Picker do
    @moduledoc """
    Shared geometry for a single selection. Both a shortcut and a mouse
    confirmation require a visible selection and its complete action label.
    """
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.TUI
    alias Lemieux.TUI.{Responsive, Takeover, Width, WizardStyle}
    alias Lemieux.TUI.Wizard.{Input, View}

    @doc "Measure an action and the rows left for choices after fixed controls and borders."
    @spec layout(
            state :: TUI.t(),
            panes :: map(),
            rows :: pos_integer(),
            fixed :: non_neg_integer(),
            action :: String.t()
          ) :: map()
    def layout(state, panes, rows, fixed, action) do
      area = Takeover.area(panes, rows + fixed + 3)
      inner = Takeover.tray_inner(area)
      button = "[#{Input.submit_label(state)} #{action}]"
      page = max(0, inner.height - fixed - 1)
      visible? = page > 0 and inner.width >= max(Width.of(button), 20)

      %{
        area: area,
        inner: inner,
        look: WizardStyle.for_state(state),
        visible?: visible?,
        page: page,
        items: [],
        button: button,
        close: "#{Input.dismiss_label(state)} close"
      }
    end

    @doc "Place a visible slice of choices while retaining their original selection indices."
    @spec choices(
            view :: map(),
            rows :: list(),
            index :: non_neg_integer() | nil,
            top :: non_neg_integer(),
            item :: (term() -> map())
          ) :: [View.item()]
    def choices(view, rows, index, top, item) do
      rows
      |> View.visible(index, view.page)
      |> Enum.with_index(top)
      |> Enum.map(fn {{choice, i}, y} ->
        line = WizardStyle.choice(item.(choice), i == index, view.inner.width, view.look)
        {{:select, i}, line, Takeover.rows(view.inner, y, 1)}
      end)
    end

    @doc "Add the visible action and as many whole key hints as the footer can show."
    @spec finish(
            view :: map(),
            items :: [View.item()],
            hints :: [String.t() | nil],
            submit? :: boolean()
          ) ::
            map()
    def finish(%{visible?: false} = view, _, _, _) do
      message = %Paragraph{text: "Enlarge · Esc close", style: view.look.warning}
      %{view | items: [{nil, message, view.inner}]}
    end

    def finish(view, items, hints, submit?) do
      footer = Takeover.rows(view.inner, view.inner.height - 1, 1)
      width = if submit?, do: Width.of(view.button), else: 0

      button =
        {:enter, %Paragraph{text: view.button, style: view.look.primary},
         %{footer | width: width}}

      rest = %{footer | x: footer.x + width, width: footer.width - width}
      padding = if submit?, do: "  ", else: ""
      caption = padding <> Responsive.hints(hints, rest.width - Width.of(padding))

      label =
        {nil, %Paragraph{text: caption, style: view.look.hint}, rest}

      %{view | items: items ++ [button, label]}
    end

    @doc "Draw the labeled picker using its measured controls."
    @spec render(view :: map(), title :: String.t()) :: list()
    def render(view, title), do: View.render(view.area, " #{title} ", view.look, view.items)
  end
end
