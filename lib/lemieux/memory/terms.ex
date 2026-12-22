defmodule Lemieux.Memory.Terms do
  @moduledoc false
  alias Lemieux.Memory.Search

  # Plain word overlap makes two paths with swapped directories, or two
  # overloads of the same function, look identical. Keep complete names
  # alongside words. A source can match a shorter name, never the reverse.
  @token ~r/[\p{L}\p{N}]+(?:[._\/-][\p{L}\p{N}]+)*/u
  @job ~r/\bjob(?:\s+#?|[-:.]\s*)(\d+)\b/iu
  @camel ~r/(?<=[\p{Ll}\d])(?=\p{Lu})|(?<=\p{Lu})(?=\p{Lu}\p{Ll})/u
  @type term_key :: String.t() | {:identifier, String.t()}

  @doc "Derives lookup keys from a query."
  @spec query(text :: String.t()) :: [term_key()]
  def query(text), do: tokens(text, :query)

  @doc "Derives index keys from a source document."
  @spec document(text :: String.t()) :: [term_key()]
  def document(text), do: tokens(text, :document)

  defp tokens(text, mode) do
    text = String.normalize(text, :nfkc)
    words = text |> split_case() |> Search.terms() |> Enum.map(&inflection/1)

    names =
      for [name] <- Regex.scan(@token, text),
          named?(name),
          variant <- variants(name, mode),
          do: {:identifier, canonical(variant)}

    # The retry count in "job 18 with 17 retries" cannot satisfy "job 17".
    ids = for [_, id] <- Regex.scan(@job, text), do: id
    jobs = Enum.map(ids, &{:identifier, "job " <> &1})
    # Replace the bare number in a query so binding it to its job can't
    # increase the weight of that one fact in automatic word matching.
    words = if mode == :query, do: words -- ids, else: words
    Enum.uniq(jobs ++ names ++ words)
  end

  defp named?(term), do: String.contains?(term, [".", "/", "_"]) or Regex.match?(@camel, term)
  defp canonical(name), do: name |> split_case() |> String.downcase() |> String.replace(" ", "_")
  defp split_case(text), do: Regex.replace(@camel, text, " ")

  defp variants(name, :query), do: [name]

  defp variants(name, :document) do
    short =
      if Regex.match?(~r|/\d+\z|, name),
        do: List.last(String.split(name, ".")),
        else: Path.basename(name)

    components = for token <- String.split(name, ["/", "."]), named?(token), do: token
    [name, short | components]
  end

  # Keep this intentionally small. Never stem a qualified identity.
  defp inflection(word) do
    if Regex.match?(~r/\A[a-z]{4,}s\z/, word) and not String.ends_with?(word, ["ss", "is", "us"]),
      do: String.slice(word, 0..-2//1),
      else: word
  end

  @doc "Checks whether matched keys are compatible with the requested terms."
  @spec compatible?(query :: [term_key()], matches :: [term_key()]) :: boolean()
  def compatible?(query, matches) do
    Enum.all?(query -- matches, fn
      {:identifier, _} -> false
      term -> not Regex.match?(~r/\d/u, term)
    end)
  end
end
