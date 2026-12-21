defmodule Lemieux.CLI.ProjectMemory.Corroboration do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.{Encoder, Ranking, RequestedFact, Snapshot}
  alias Lemieux.Memory.Terms

  # Each entry belongs to one tested document format, model tag and
  # immutable set of weights. A different tag for the same digest can
  # change the input prefix. Unknown models can still rank and suggest.
  @models %{
    "nomic-embed-text:v1.5" =>
      {"0a109f422b47e3a30ba2b10eca18548e944e8a23073ee3f3e947efcf3c45e59f", 0.70},
    "all-minilm:latest" =>
      {"1b226e2802dbb772b5fc32a58f103ca1804ef7501331012de126ab22f67475ef", 0.55}
  }

  @spec enabled?(encoder :: Encoder.t(), digest :: binary()) :: boolean()
  def enabled?(encoder, digest), do: is_float(floor_for(encoder, digest))

  defp floor_for(%{mode: "auto", model: model, embedder: %{id: "local:" <> id}}, digest) do
    with {^digest, floor} <- @models[model],
         [port, ^model] <- String.split(id, ":", parts: 2),
         {number, ""} when number in 1..65_535 <- Integer.parse(port) do
      floor
    else
      _ -> nil
    end
  end

  defp floor_for(_, _), do: nil

  # Only the winner of the existing combined ranking can advance.
  # An ambiguous word result never reaches this point. Compare every
  # distinct competitor before truncation, including weak word matches.
  @spec decide(
          request :: map(),
          digest :: binary(),
          query :: map(),
          rows :: list(),
          documents :: list()
        ) ::
          term()
  def decide(r, digest, q, rows, documents) do
    with %{outcome: :ranked, pins: [pin | _]} <- Ranking.rank(rows, q.limit),
         best = Enum.find(rows, &(&1.pin == pin)),
         true <- Ranking.vector_match?(best) do
      qualify(floor_for(r.encoder, digest), {best, rows}, documents, q, r.visible)
    else
      %{outcome: :conflict} -> :conflict
      _ -> :miss
    end
  end

  defp qualify(floor, {best, rows}, documents, q, visible) do
    with true <- is_float(floor) and clear?(best, rows, floor),
         false <- MapSet.member?(visible, best.pin["entry_id"]),
         %{text: quote} <- Enum.find(documents, &(&1.pin == best.pin)),
         true <- answers?(q, quote) do
      if competing?(documents, best, q), do: :conflict, else: {:select, best.pin}
    else
      _ -> {:proposed, Snapshot.fingerprint(best.pin)}
    end
  end

  # The lexical gate catches competing strong word hits. Two paraphrases
  # can both meet the answer test below that gate. Even a large vector
  # lead cannot decide which of two current answers to use. An answer
  # needs two literal anchors, so rows with fewer cannot qualify.
  defp competing?(documents, best, q) do
    Enum.any?(documents, fn row ->
      length(row.words) >= 2 and Ranking.source(row) != best.source and answers?(q, row.text)
    end)
  end

  defp clear?(best, rows, floor) do
    best.semantic >= floor and best.lexical >= 0.50 and
      Enum.all?(rows, fn row ->
        best.source == row.source or best.semantic - row.semantic >= 0.10
      end)
  end

  # Even a perfect score cannot distinguish "rebuild thumbnails" from
  # "rebuild only corrupted thumbnails". Match one narrow question form
  # and prove its answer type and subject in the approved span alone.
  # A key, alias or model description is never evidence for either.
  @restricted ~r/\b(?:no|not|never|without|except|only|unless|instead|before|previous\w*|formerly|used to|deprecated|old|why|who|whose)\b|n['’]t\b/iu
  @command ~r/\b(?:run|use|invoke|execute|with)\s+(?:['`][^'`\n]+['`]|(?:[\w.-]*\/)+[\w.-]+|(?:make|git|mix|npm|pnpm|yarn|bun|cargo|python3?|go|docker|bundle|rake|gradle|mvn|just|uv|poetry|pip|ruby|node|bash|sh)\s+[\w.:-]+)/iu
  @callable ~r/\b(?:[a-z]\w*[A-Z]\w+|[a-z]\w*_\w+|[a-z]\w*\/\d+|[a-z]\w*\([^)]*\))(?!\w)/u
  @amount ~S"(?:\d+|zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|twenty|thirty|forty|fifty|hundred)"
  @count ~r/(?<![\w.\/:-])#{@amount}\s+([\p{L}]+)\b/iu
  @duration ~r/(?<![\w.\/:-])#{@amount}\s*(?:milliseconds?|ms|seconds?|minutes?|hours?|days?|weeks?|months?|years?)\b/iu
  @bound ~r/\b(?:at most|up to|max(?:imum)?(?: of)?|(?:limit|cap)(?:\s+[\w-]+){0,5}\s+(?:at|to|of))\s+#{@amount}(?![\w\/:-]|\.\d|\s*(?:am|pm)\b)/iu

  @library ~r/\b(?:[Uu]s(?:e|ing)|with|through|via)\s+(?:lib[a-z][\w-]+|[A-Z][a-zA-Z]*[A-Z0-9][\w-]+|`[\w.-]+`)(?!\w)/u
  @keyboard ~r/\b(?:Esc(?:ape)?|Tab|Shift|Return|Enter|Space|Alt|Control|Ctrl|Delete|Backspace|F\d{1,2}|Arrow\S+)\b/u
  @unit ~r/\b(?:(?:milli|centi|kilo|mega|giga|micro|hecto)?(?:met(?:er|re)|byte|bit|gram|pascal|lit(?:er|re)|second|hertz)s?|inch(?:es)?|pounds?|feet|miles?|pixels?|points?|degrees?)\b/iu
  @rate ~r/\b\d+(?:\.\d+)?\s*(?:[kmg]?(?:bps|bit\/s))\b/iu
  @assignment ~r/\b(?:set|assign)\s+([\w.]+)\s+(?:to|=)\s+\S+/iu

  @spec answers?(query :: map(), quote :: String.t()) :: boolean()
  def answers?(q, quote) do
    with false <- Regex.match?(@restricted, q.text) or Regex.match?(@restricted, quote),
         true <- RequestedFact.covered?(q.text, quote),
         {:ok, terms} <- subject(q, quote) do
      covered?(terms, Terms.document(quote))
    else
      _ -> false
    end
  end

  # Attribute names are removable only for a direct request with a
  # recognizable value. A library *version* or the output of a command
  # still needs support for the additional detail.
  @attributes [
    {~r/^\s*(?:which|what) (?:shell |cli )?command\b/iu, @command, ~w(shell cli command run)},
    {~r/^\s*(?:which|what) (?:function|method|hook)\b/iu, @callable, ~w(function method hook)},
    {~r/^\s*(?:which|what) library\b/iu, @library, ~w(library)},
    {~r/^\s*(?:which|what) key\b/iu, @keyboard, ~w(key)},
    {~r/^\s*(?:which|what) units?\b/iu, @unit, ~w(unit)},
    {~r/^\s*(?:which|what) bitrate\b/iu, @rate, ~w(bitrate)},
    {~r/^\s*(?:how long|what (?:is )?(?:the )?.*duration)\b/iu, @duration,
     ~w(long last duration)},
    {~r/\b(?:maximum|limit|cap)\b/iu, @bound, ~w(maximum limit cap)}
  ]

  defp subject(q, quote) do
    case Enum.find(@attributes, fn {ask, _, _} -> Regex.match?(ask, q.text) end) do
      {_, form, words} -> require_value(Regex.match?(form, quote), q.words -- words)
      nil -> detail(q, quote)
    end
  end

  defp detail(q, quote) do
    cond do
      Regex.match?(~r/^\s*(?:on )?(?:which|what) date\b/iu, q.text) ->
        require_value(RequestedFact.scheduled?(quote), q.words -- ["date"])

      Regex.match?(~r/^\s*what kind of (?:archive|file)\b/iu, q.text) ->
        require_value(RequestedFact.format?(quote), q.words -- ["kind"])

      Regex.match?(~r/^\s*(?:which|what) \w+ value\b/iu, q.text) ->
        require_value(assigned?(q.words, quote), q.words -- ~w(value mark enable))

      Regex.match?(~r/^\s*(?:how many|what number of)\b/iu, q.text) ->
        count(q.words, quote)

      true ->
        :unsupported
    end
  end

  defp assigned?(words, quote) do
    Enum.any?(Regex.scan(@assignment, quote), fn [_, name] ->
      Enum.any?(Terms.query(name), &(match?({:identifier, _}, &1) and &1 in words))
    end)
  end

  # "Add crop marks after 6 hours" doesn't say how many crop marks
  # to add. Bind the count to its noun and the duration to its unit.
  # Digits in dates, times, identifiers and version numbers don't count.
  defp count([_, noun | _] = words, quote) do
    match = Enum.any?(Regex.scan(@count, quote), fn [_, word] -> Terms.query(word) == [noun] end)
    require_value(match, tl(words))
  end

  defp count(_, _), do: :unsupported

  defp require_value(true, words), do: {:ok, words}
  defp require_value(false, _), do: :unsupported

  # Permit one ordinary verb inflection or equivalent action alongside
  # literal subject words. Identifiers and numbers always match as units.
  @actions [
    ~w(run execute invoke),
    ~w(check validate verify),
    ~w(create generate),
    ~w(start begin),
    ~w(keep retain)
  ]
  defp covered?(words, content) do
    subject = words -- ~w(please can should use)
    missing = subject -- content

    length(subject) >= 2 and length(subject) - length(missing) >= 2 and
      Terms.compatible?(subject, content) and variant?(missing, content)
  end

  defp variant?([], _), do: true

  defp variant?([word], content) when is_binary(word) do
    word = String.replace_suffix(word, "ie", "y")
    actions = Enum.find(@actions, [], &(word in &1))

    word in content or Enum.any?(actions, &(&1 in content)) or
      case Regex.run(~r/^([a-z]{4,})(?:ed|ing)$/, word) do
        [_, stem] -> stem in content or (stem <> "e") in content
        nil -> false
      end
  end

  defp variant?(_, _), do: false
end
