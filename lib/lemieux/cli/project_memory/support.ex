defmodule Lemieux.CLI.ProjectMemory.Support do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.Ranking
  alias Lemieux.Memory.Terms

  @incidental ~w(please remind me use using used)
  @reference ~w(handle happen goes run)
  # An attribute word alone provides no support. Accept a conventional
  # spelling of its value only alongside the ordinary word threshold.
  @format ~r/\b(?:CSV|TSV|JSONL?|NDJSON|XML|HTML|YAML|TOML|Parquet|PDF|PNG|JPEG|SVG|WebP|UTF-?8)\b/iu
  @tests ~r/\b(?:unit|integration|smoke|regression|acceptance|end[- ]to[- ]end) suite\b/iu
  @place ~r/\b(?:in|into|at|from|under|inside)\s+([[:alnum:]_.-]*\/\S+|the\s+[\p{L}\d_-]+(?:\s+[\p{L}\d_-]+){0,2})/iu
  @period ~r/\b(?:seconds?|minutes?|hours?|days?|weeks?|months?|quarters?|years?|morning|evening|past|future|next|format)\b/iu
  @time ~r/\b(?:midnight|noon|[0-2]?\d:\d\d|[ap]m|utc|(?:mon|tues|wednes|thurs|fri|satur|sun)days?)\b/iu

  # Preserve the old word threshold as a minimum, including its veto on
  # competing matches. Two matching nouns alone cannot justify dropping
  # the word that specified the requested fact (for example "encrypted").
  @spec choose(documents :: list(), query :: map(), visible :: MapSet.t()) :: term()
  def choose(documents, query, visible) do
    rows = Enum.filter(documents, &(&1.words != [] and Terms.compatible?(query.words, &1.words)))

    matches =
      rows
      |> Enum.filter(&enough?(length(&1.words), length(query.words)))
      |> Enum.sort_by(&{-length(&1.words), &1.pin["key"]})
      |> Enum.uniq_by(&Ranking.source/1)

    cond do
      Enum.any?(matches, &MapSet.member?(visible, &1.pin["entry_id"])) ->
        {:error, :visible}

      length(matches) > 1 ->
        kinds = Enum.uniq_by(matches, & &1.pin["kind"])
        {:error, if(length(kinds) > 1, do: :conflict, else: :ambiguous)}

      matches != [] ->
        support(hd(matches), query)

      rows != [] ->
        {:abstain, :unsupported}

      true ->
        {:abstain, :miss}
    end
  end

  defp enough?(hits, total), do: hits >= 2 and 3 * hits >= 2 * total

  # Aliases name an approved source. A fragment of an alias cannot fill
  # in a missing fact from its quote or rename part of a code identifier.
  defp support(row, q) do
    # A key can find a candidate or veto a competing match. Outside a
    # literal lookup its name cannot establish a fact or an identifier.
    # A "bank.currency" key might say only which currency to use.
    terms = Terms.document(row.text)
    missing = q.words -- terms
    hits = length(q.words) - length(missing)

    cond do
      row.alias != nil and reviewed?(row, q) ->
        {:ok, row.pin, :alias}

      row.alias != nil and row.words -- terms != [] ->
        {:abstain, :unsupported}

      enough?(hits, length(q.words)) and supported?(q, missing -- @incidental, row.text) ->
        {:ok, row.pin, :words}

      true ->
        {:abstain, :unsupported}
    end
  end

  defp reviewed?(row, q) do
    words = Terms.query(row.alias)

    (words == q.words and question(q.text) == question(row.alias)) or
      attribute?(q, words, row.text)
  end

  # A reviewed "paper size" can answer "which size" when the original
  # quote independently names the entire subject of the question.
  defp attribute?(%{words: [what | rest], text: text}, words, quote) when is_binary(what) do
    subject = rest -- @incidental

    what == List.last(words) and Regex.match?(~r/^\s*(?:which|what)\s/iu, text) and
      is_nil(question(text)) and length(subject) >= 2 and subject -- Terms.document(quote) == []
  end

  defp attribute?(_, _, _), do: false

  # Word matching drops question words, which can turn "where do we keep"
  # into an apparently perfect match for a retention period. Require the
  # requested kind of evidence even when every other word matches.
  defp supported?(q, missing, text) do
    named = Enum.any?(q.words, &match?({:identifier, _}, &1))

    case question(q.text) do
      :place -> missing -- ~w(come saved stored) == [] and location?(text)
      :time -> variants?(missing, text) and Regex.match?(@time, text)
      :other -> false
      nil -> detail?(missing, named, text)
    end
  end

  # Require a path or a named destination. Phrases like "in the CSV
  # format" and "in the next week" describe a different property.
  defp location?(text) do
    Enum.any?(Regex.scan(@place, text), fn [_, phrase] ->
      not Enum.any?([@time, @period, @format], &Regex.match?(&1, phrase))
    end)
  end

  defp detail?(["format"], _, text), do: Regex.match?(@format, text)
  defp detail?(["test"], true, text), do: Regex.match?(@tests, text)
  defp detail?(missing, true, _), do: missing -- @reference == []
  defp detail?(missing, false, text), do: variants?(missing, text)

  defp question(text) do
    cond do
      Regex.match?(~r/\b(?:who|why|whose)\b/iu, text) -> :other
      Regex.match?(~r/\bwhere\b/iu, text) -> :place
      Regex.match?(~r/\bwhen\b/iu, text) -> :time
      true -> nil
    end
  end

  defp variants?([], _), do: true

  defp variants?([verb], text) when is_binary(verb) do
    case Regex.run(~r/^([a-z]{4,})(?:ed|ing)$/, verb) do
      [_, base] -> Enum.any?(Terms.document(text), &(&1 in [base, base <> "e"]))
      nil -> false
    end
  end

  defp variants?(_, _), do: false
end
