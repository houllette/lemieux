if Code.ensure_loaded?(ExRatatui.CodeBlock) do
  defmodule Lemieux.TUI.ToolText.Preview do
    @moduledoc """
    Bounded rolling preview of streamed tool output.

    Retains only the first two complete lines, last two complete lines, and
    bounded line-length metadata so live `{:tool_delta, _}` updates stay O(1)
    in retained memory and O(chunk_size) per delta.
    """

    @output_lines 4
    @max_line_chars 1_024

    defstruct first: [],
              last: [],
              current: "",
              current_len: 0,
              total_lines: 1,
              max_line_length: 0

    @typedoc "Bounded rolling preview state for streamed tool output."
    @type t :: %__MODULE__{
            first: [String.t()],
            last: [String.t()],
            current: String.t(),
            current_len: non_neg_integer(),
            total_lines: pos_integer(),
            max_line_length: non_neg_integer()
          }

    @doc "Returns an empty bounded rolling tool-output preview."
    @spec new() :: t()
    def new, do: %__MODULE__{}

    @doc "Appends a streamed text chunk in O(chunk_size) time and O(1) retained memory."
    @spec append(preview :: t(), chunk :: String.t()) :: t()
    def append(%__MODULE__{} = preview, ""), do: preview

    def append(%__MODULE__{} = preview, chunk) when is_binary(chunk) do
      [head | tail] = String.split(chunk, "\n")
      preview = append_current(preview, head)

      Enum.reduce(tail, preview, fn next_piece, acc ->
        acc |> commit_line() |> append_current(next_piece)
      end)
    end

    @doc "Returns the collapsed preview lines and optional hidden-lines marker."
    @spec collapsed(preview :: t()) :: {[String.t()], String.t() | nil}
    def collapsed(%__MODULE__{total_lines: total, first: first, current: current})
        when total <= 3,
        do: {first ++ [current], nil}

    def collapsed(%__MODULE__{total_lines: 4, first: first, last: last, current: current}),
      do: {first ++ [List.last(last), current], nil}

    def collapsed(%__MODULE__{total_lines: total, first: first, last: last, current: current}) do
      hidden = total - @output_lines

      {first ++ [List.last(last), current],
       "… #{hidden} lines hidden · full result in transcript"}
    end

    defp append_current(%__MODULE__{} = preview, ""), do: preview

    defp append_current(%__MODULE__{current_len: len} = preview, piece)
         when len >= @max_line_chars do
      next_len = len + String.length(piece)

      %{
        preview
        | current_len: next_len,
          max_line_length: max(preview.max_line_length, next_len)
      }
    end

    defp append_current(%__MODULE__{current: current, current_len: len} = preview, piece) do
      piece_len = String.length(piece)
      remaining = @max_line_chars - len
      kept = if piece_len <= remaining, do: piece, else: String.slice(piece, 0, remaining)
      next_len = len + piece_len

      %{
        preview
        | current: current <> kept,
          current_len: next_len,
          max_line_length: max(preview.max_line_length, next_len)
      }
    end

    defp commit_line(%__MODULE__{first: first, last: last, current: line} = preview) do
      next_first = if length(first) < 2, do: first ++ [line], else: first

      next_last =
        case last do
          [] -> [line]
          [only] -> [only, line]
          [_older, newer] -> [newer, line]
        end

      %{
        preview
        | first: next_first,
          last: next_last,
          current: "",
          current_len: 0,
          total_lines: preview.total_lines + 1
      }
    end
  end
end
