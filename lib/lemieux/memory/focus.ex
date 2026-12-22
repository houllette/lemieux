defmodule Lemieux.Memory.Focus do
  @moduledoc false

  alias Lemieux.Memory
  alias Lemieux.Memory.Terms

  # A request for a measurement, an exception or a change isn't answered
  # by the standing decision. Explicit search remains available.
  @different ~w(statistics stats metrics count counts exceptions exception status live currently now online today latest uptime change replace revise forget withdraw override revoke ignore instead)
  @continue ~r/\A(?:please\s+)?(?:continue|resume|carry on)(?:\s+(?:the\s+)?(?:(?:last|previous|current|same)\s+)?(?:task|work))?[.!]?\z/iu

  @doc "Checks whether a standing decision could answer the prompt."
  @spec eligible?(query :: String.t()) :: boolean()
  def eligible?(query) do
    words = Memory.search_terms(query)

    not Enum.any?(words, &(&1 in @different)) and
      not Regex.match?(
        ~r/\b(?:how (?:many|much|long|often|recently)|when (?:was|were|did|has|have)|what (?:day|date) (?:was|did)|who (?:owns|is responsible)|(?:other|different|another|new) (?:project|repo(?:sitory)?|workspace|customer|account|tenant))\b/iu,
        query
      )
  end

  @doc "Recognizes a follow-up that refers to the prior focus."
  @spec continuation?(query :: String.t()) :: boolean()
  def continuation?(query), do: Regex.match?(@continue, String.trim(query))

  @doc "Chooses a supported decision or declines to focus the request."
  @spec choose(decisions :: [map()], query :: String.t()) :: {:ok, map()} | :miss | :skip
  def choose(decisions, query) do
    cond do
      not eligible?(query) -> :skip
      continuation?(query) -> continuation(decisions)
      true -> rank(decisions, query)
    end
  end

  defp continuation([only]), do: {:ok, only}
  defp continuation(_), do: :skip

  defp rank(rows, query) do
    words = Terms.query(query)

    matches =
      for row <- rows,
          terms = MapSet.new(Terms.document(row["key"] <> " " <> row["excerpt"])),
          common = Enum.filter(words, &MapSet.member?(terms, &1)),
          hits = length(common),
          hits >= 2 and 3 * hits >= 2 * length(words),
          Terms.compatible?(words, common),
          do: row

    case matches do
      [only] -> {:ok, only}
      [] -> :miss
      _ -> :skip
    end
  end
end
