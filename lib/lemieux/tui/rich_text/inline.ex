if Code.ensure_loaded?(ExRatatui.Text.Line) do
  defmodule Lemieux.TUI.RichText.Inline do
    @moduledoc false

    alias ExRatatui.Style
    alias Lemieux.TUI.Theme

    @markdown_link ~r/\[([^\]\n]+)\]\((<?[^\s)>]+>?)(?:\s+"[^"]*")?\)/
    @bare_url ~r/(?:https?:\/\/|file:\/\/)[^\s<>()\[\]]+/
    @local_path ~r/(?<![\w:])(?:\.{1,2}\/|~\/|\/|[\w.-]+\/)[\w.\/-]*\.[[:alnum:]_-]+(?::\d+(?::\d+)?)?/

    # A table can clip the destination down to just the label. Keep the
    # target with the style through wrapping, emphasis and ellipsis placement.
    @type style :: Style.t() | {:link, Style.t(), String.t()}

    @doc "Parses inline bold, italic, code spans, and links into styled text segments."
    @spec parse(text :: String.t(), style :: Style.t(), theme :: Theme.t()) ::
            [{String.t(), style()}]
    def parse("", style, _theme), do: [{"", style}]
    def parse(text, style, theme), do: parse_next(text, style, theme)

    @doc "Adds style modifiers without duplicating existing ones."
    @spec modifiers(style :: style(), added :: [atom()]) :: style()
    def modifiers({:link, style, target}, added), do: {:link, modifiers(style, added), target}

    def modifiers(style, added),
      do: %{style | modifiers: Enum.uniq(style.modifiers ++ added)}

    defp parse_next("", _style, _theme), do: []

    defp parse_next(text, style, theme) do
      case next_marker(text) do
        nil ->
          [{text, style}]

        {index, {:link, length, label, destination}} ->
          <<plain::binary-size(^index), rest::binary>> = text
          tail = binary_part(rest, length, byte_size(rest) - length)
          target = destination |> String.trim_leading("<") |> String.trim_trailing(">")

          token(plain, style) ++
            [
              link("↗ #{label} (#{target})", target, style, theme)
              | parse_next(tail, style, theme)
            ]

        {index, {:bare_link, length}} ->
          <<plain::binary-size(^index), marked::binary>> = text
          <<target::binary-size(^length), tail::binary>> = marked

          token(plain, style) ++
            [link(target, target, style, theme) | parse_next(tail, style, theme)]

        {index, marker} ->
          <<plain::binary-size(^index), marked::binary>> = text

          after_open =
            binary_part(marked, byte_size(marker), byte_size(marked) - byte_size(marker))

          case :binary.match(after_open, marker) do
            {close_at, _length} ->
              <<inside::binary-size(^close_at), rest::binary>> = after_open
              tail = binary_part(rest, byte_size(marker), byte_size(rest) - byte_size(marker))

              token(plain, style) ++
                marked(inside, marker, style, theme) ++ parse_next(tail, style, theme)

            :nomatch ->
              token(plain <> marker, style) ++ parse_next(after_open, style, theme)
          end
      end
    end

    defp link(label, target, style, theme) do
      {label, {:link, %{style | fg: theme.tools.search, modifiers: [:underlined]}, target}}
    end

    defp next_marker(text) do
      markers =
        Enum.flat_map(["**", "*", "`"], fn marker ->
          case :binary.match(text, marker) do
            {index, _length} -> [{index, marker}]
            :nomatch -> []
          end
        end)

      links =
        case Regex.run(@markdown_link, text, return: :index) do
          [{index, length}, {label_start, label_length}, {target_start, target_length}] ->
            label = binary_part(text, label_start, label_length)
            target = binary_part(text, target_start, target_length)
            [{index, {:link, length, label, target}}]

          _none ->
            []
        end

      bare_links =
        Enum.flat_map([@bare_url, @local_path], fn pattern ->
          case Regex.run(pattern, text, return: :index) do
            [{index, length}] ->
              candidate = binary_part(text, index, length)
              trimmed = String.replace(candidate, ~r/[.,;:!?]+$/, "")
              [{index, {:bare_link, byte_size(trimmed)}}]

            _none ->
              []
          end
        end)

      Enum.min_by(
        markers ++ links ++ bare_links,
        fn
          {index, {:link, _length, _label, _target}} -> {index, 0}
          {index, {:bare_link, _length}} -> {index, 0}
          {index, marker} -> {index, -byte_size(marker)}
        end,
        fn -> nil end
      )
    end

    defp marked(inside, "**", style, theme),
      do: parse(inside, modifier(style, :bold), theme)

    defp marked(inside, "*", style, theme),
      do: parse(inside, modifier(style, :italic), theme)

    defp marked(inside, "`", style, theme),
      do: [{inside, %{style | fg: theme.blocks.code, bg: theme.blocks.code_bg}}]

    defp modifier(style, modifier), do: modifiers(style, [modifier])
    defp token("", _style), do: []
    defp token(text, style), do: [{text, style}]
  end
end
