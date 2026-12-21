defmodule Lemieux.Memory.Focus do
  @moduledoc false

  alias Lemieux.Memory

  # A request for a measurement, an exception or a change isn't answered
  # by the standing decision. Explicit search remains available.
  @different ~w(statistics stats metrics count counts exceptions exception status live currently uptime change replace revise forget withdraw override revoke ignore instead)
  @continue ~r/\A(?:please\s+)?(?:continue|resume|carry on)(?:\s+(?:the\s+)?(?:(?:last|previous|current|same)\s+)?(?:task|work))?[.!]?\z/iu

  @spec eligible?(query :: String.t()) :: boolean()
  def eligible?(query) do
    words = Memory.search_terms(query)

    not Enum.any?(words, &(&1 in @different)) and
      not Regex.match?(~r/\b(?:how many|how much|who (?:owns|is responsible))\b/iu, query)
  end

  @spec choose(decisions :: [map()], query :: String.t()) :: {:ok, map()} | :miss | :skip
  def choose(decisions, query) do
    if Regex.match?(@continue, String.trim(query)) do
      case decisions do
        [only] -> {:ok, only}
        _ -> :skip
      end
    else
      rank(decisions, query)
    end
  end

  defp rank(rows, query) do
    words = MapSet.new(Memory.search_terms(query))

    matches =
      for row <- rows,
          terms = MapSet.new(Memory.search_terms(row["key"] <> " " <> row["excerpt"])),
          common = MapSet.intersection(words, terms),
          hits = MapSet.size(common),
          hits >= 2 and 3 * hits >= 2 * MapSet.size(words),
          Enum.all?(MapSet.difference(words, common), &(not Regex.match?(~r/\d/u, &1))),
          do: row

    case matches do
      [only] -> {:ok, only}
      [] -> :miss
      _ -> :skip
    end
  end
end
