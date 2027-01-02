defmodule Lemieux.TUI.Responsive do
  @moduledoc "Width-aware chrome: static when it fits, slowly looping when it does not."
  alias Lemieux.TUI.Width

  @doc "Keeps screen identity fixed while overflowing metadata loops to its right."
  @spec header(
          identity :: String.t(),
          metadata :: String.t(),
          width :: non_neg_integer(),
          frame :: non_neg_integer(),
          trailing :: String.t()
        ) :: String.t()
  def header(identity, metadata, width, frame, trailing \\ " ")

  def header(identity, _metadata, width, _frame, _trailing) when width < 8,
    do: fit(identity, width)

  def header(identity, metadata, width, frame, trailing) do
    text = identity <> " · " <> metadata <> trailing

    if Width.of(text) <= width do
      text
    else
      # A long identity must leave some room for metadata. Its shortened form
      # stays fixed too; scrolling the full prefix would hide the workspace.
      fixed = fixed_header(identity, width)
      fixed <> scroll(metadata, max(width - Width.of(fixed), 0), frame)
    end
  end

  @doc "Whether the visible metadata needs an animation clock."
  @spec header_scrolling?(
          identity :: String.t(),
          metadata :: String.t(),
          width :: non_neg_integer()
        ) :: boolean()
  def header_scrolling?(_identity, _metadata, width) when width < 8, do: false

  def header_scrolling?(identity, metadata, width),
    do: Width.of(metadata) > max(width - Width.of(fixed_header(identity, width)), 0)

  defp fixed_header(identity, width) do
    budget =
      if Width.of(identity) + 3 < width,
        do: Width.of(identity),
        else: max(width - min(16, div(width, 3)) - 3, 0)

    fit(identity, budget) <> " · "
  end

  @doc "Shortens over-wide text with an ellipsis without splitting a grapheme."
  @spec fit(text :: String.t(), width :: non_neg_integer()) :: String.t()
  def fit(_text, width) when width <= 0, do: ""

  def fit(text, width) do
    if Width.of(text) <= width do
      text
    else
      {prefix, _rest} = Width.split(text, width - 1)
      if Width.of(prefix) < width, do: prefix <> "…", else: "…"
    end
  end

  @doc "Keep the distinguishing suffix of a path or qualified command."
  @spec fit_tail(text :: String.t(), width :: integer()) :: String.t()
  def fit_tail(text, width), do: text |> String.reverse() |> fit(width) |> String.reverse()

  @doc "Show complete key hints in priority order, skipping any that no longer fit."
  @spec hints(parts :: [String.t() | nil], width :: integer()) :: String.t()
  def hints(parts, width) do
    Enum.reduce(parts, "", fn
      part, acc when part in [nil, ""] ->
        acc

      part, acc ->
        next = if acc == "", do: part, else: acc <> " · " <> part
        if Width.of(next) <= width, do: next, else: acc
    end)
  end

  @doc "Packs complete labelled values in order; an individually over-wide value gets an ellipsis."
  @spec pages(items :: [{atom(), String.t()}], width :: non_neg_integer()) :: [
          {[atom()], String.t()}
        ]
  def pages(_items, width) when width <= 0, do: [{[], ""}]

  def pages(items, width) do
    {finished, keys, text} =
      Enum.reduce(items, {[], [], ""}, fn {key, value}, {finished, keys, text} ->
        value = fit(value, width)
        combined = if keys == [], do: value, else: text <> " · " <> value

        if Width.of(combined) <= width do
          {finished, [key | keys], combined}
        else
          {[{Enum.reverse(keys), text} | finished], [key], value}
        end
      end)

    Enum.reverse([{Enum.reverse(keys), text} | finished])
  end

  @doc "Shows a cell-width window, advancing one column per screen-clock frame."
  @spec scroll(text :: String.t(), width :: non_neg_integer(), frame :: non_neg_integer()) ::
          String.t()
  def scroll(_text, width, _frame) when width <= 0, do: ""

  def scroll(text, width, frame) do
    if Width.of(text) <= width do
      text
    else
      loop = text <> "   ·   "
      offset = rem(frame, Width.of(loop))
      window = window(String.graphemes(loop <> loop), offset)
      {visible, _rest} = Width.split(window, width)
      # A double-width grapheme clipped at the right edge leaves a blank cell.
      # Keep that cell in the window so a badge beside it stays stationary.
      case width - Width.of(visible) do
        padding when padding >= 0 -> visible <> String.duplicate(" ", padding)
        _too_wide -> String.duplicate(" ", width)
      end
    end
  end

  defp window(chars, 0), do: Enum.join(chars)

  defp window([char | rest], offset) do
    columns = Width.grapheme(char)

    if columns <= offset,
      do: window(rest, offset - columns),
      else: String.duplicate(" ", columns - offset) <> Enum.join(rest)
  end
end
