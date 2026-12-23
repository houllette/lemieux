defmodule Lemieux.CLI.ProjectMemory.RequestedFact do
  @moduledoc false
  alias Lemieux.Memory.Terms

  # Overlap can identify the right *subject* while losing the question.
  # Check the actual approved span, never the key, hint or search metadata.
  # These are vetoes. Passing one cannot make a weak or ambiguous hit win.
  @scope ~r/\b(?:no|not|never|without|except|only|unless|instead|previous\w*|formerly|used to|deprecated|old)\b|n['’]t\b/iu
  @flag ~r/(?<![\w-])--?[a-zA-Z][\w-]*(?:=[\w.\/-]+)?/u
  @dry ~r/\bdry[ -]?run\b/iu
  @switch ~r/\b(?:flags?|switches|options?)\b/iu
  @arguments ~r/\b(?:arg(?:ument)?s?|params?|parameters?|signature|arity)\b/iu
  @signature ~r/(?:\w+\([^)]*\)|\b(?:takes?|accepts?|expects?|requires?|receives?|arguments?:|parameters?:)\s+(?!(?:any |several |some )?(?:args?|arguments?|parameters?|params?)\b)[\w"'`-]+|\b(?:no|zero|one|two|three|\d+)\s+(?:arguments?|parameters?))/iu
  @output ~r/\b(?:print|emit|return|output|stdout|stderr|display)s?\b/iu
  @result ~r/\b(?:(?:prints?|emits?|returns?|outputs?|displays?|writes?)\s+\S+|(?:stdout|stderr|output|return value)(?:\s+(?:is|contains)|:)\s+\S+)/iu
  @format ~r/\b(?:CSV|TSV|JSONL?|NDJSON|XML|HTML|YAML|TOML|Parquet|PDF|PNG|JPEG|SVG|WebP|WebVTT|FLAC|MP3|MP4|WAV|OGG|AAC|MPEG|ZIP|TAR|GZIP|UTF-?(?:8|16)|CBOR|Protobuf|Avro|Markdown|binary|plain text)\b/iu
  @path ~r/(?:^|[\s'"`])[.~\/\w-]*\/[\w.\/-]+/u
  @place ~r/\b(?:in|into|at|from|on|under|inside|to)\s+(?:the\s+)?([\w-]+(?:\s+[\w-]+){0,3}\s+(?:folder|directory|bucket|device|server|store|queue|notebook|repository|database|office|mirror|summary|spool|channel|drive|volume|registry|cache))\b/iu
  @where ~r/\b(?:where|(?:which|what) (?:directory|path|location)|file path|the location|location of)\b/iu
  @period ~r/\b(?:seconds?|minutes?|hours?|days?|weeks?|months?|quarters?|years?|morning|evening|past|future|next|format)\b/iu
  @date ~r/\b(?:\d{4}-\d\d-\d\d|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\w*\s+\d{1,2})\b/iu
  @time ~r/\b(?:midnight|noon|[0-2]?\d:\d\d|[ap]m|utc|(?:mon|tues|wednes|thurs|fri|satur|sun)days?)\b/iu

  @predicate ~r/^\s*(?:can|could|will|would|may|must|is|are|was|were|did|do|does|has|have|how does)\b/iu
  @name ~r/^\s*(?:which|what)(?: is| are)?\b.*\b(?:name|title|identifier|label)s?\s*\??\s*$/iu
  @scale ~r/^\s*(?:how (?:thick|thin|wide|tall|deep)|(?:which|what)(?: is| are)?(?: the)? (?:dimensions?|width|height|depth|thickness))\b/iu
  @length ~r/\b\d+(?:\.\d+)?\s*(?:[cmkµ]?m|in|ft|px|pt|[cd]?pi|pixels?|points?|feet|inch(?:es)?|(?:milli|centi|kilo)?met(?:er|re)s?)\b|\b\d+\s*[x×]\s*\d+\b/iu
  @volume ~r/^\s*(?:how loud|(?:what|which)(?: is)?(?: the)? (?:volume level|loudness))\b/iu
  @level ~r/\b(?:\d+(?:\.\d+)?\s*(?:dB[A-Z]?|decibels?)|loud|quiet|soft|silent)\b/iu
  @rate ~r/^\s*(?:at )?(?:which|what)(?: is)?(?: the)? (?:rate|frequency)\b/iu
  @ratio ~r/\b\d+(?:\.\d+)?\s*(?:%|(?:percent|[kmgt]?Hz|fps|[kmgt]?bps|per\s+\w+)\b|\/\w+)/iu
  @schema ~r/\bschema\b/iu
  @shape ~r/\bschema\s+(?:is|has|contains|requires|includes|defines|uses)\s+\S+|(?:fields?|schema):\s+\S+|\{[^{}]+:[^{}]+\}/iu

  @doc "Checks whether the approved source span supports the question."
  @spec supported?(row :: map(), question :: String.t()) :: boolean()
  def supported?(row, question) do
    literal = row["kind"] == "decision" and String.downcase(String.trim(question)) == row["key"]
    literal or (covered?(question, row["excerpt"]) and subject?(row, question))
  end

  # A closed question asks whether a specific predicate holds. Losing
  # even one qualifier (who can use the feature, whether it is async)
  # can turn the answer into a claim the source never made. A key may
  # locate a decision, but cannot cover one gap and hide a second one.
  defp subject?(%{"excerpt" => quote} = row, question) do
    missing = Terms.query(question) -- Terms.document(quote)
    details = missing -- ~w(can could will would may must please use each s)
    label = Terms.document(row["key"] || "")

    cond do
      Regex.match?(@predicate, question) -> predicate?(details, question)
      Regex.match?(@name, question) -> details -- ~w(name title identifier label) == []
      row["kind"] != "decision" -> true
      true -> (details -- label) in [details, []]
    end
  end

  defp predicate?([], _), do: true

  # In "how does f handle X?" the operation on X is the answer. A
  # condition on X still needs literal evidence.
  defp predicate?(["handle"], question), do: Regex.match?(~r/^\s*how does\b/iu, question)

  defp predicate?([word], question) when word in ~w(accept support take),
    do: flags(question) != [] or Regex.match?(@dry, question)

  defp predicate?(_, _), do: false

  @doc "Tests the quoted text for the particular fact the question asks for."
  @spec covered?(question :: String.t(), quote :: String.t()) :: boolean()
  def covered?(question, quote) do
    preserves_scope?(question, quote) and flags(question) -- flags(quote) == [] and
      (not Regex.match?(@where, question) or location?(quote)) and
      Enum.all?(requirements(question), fn evidence ->
        Enum.any?(evidence, &Regex.match?(&1, quote))
      end)
  end

  # Adding the command name can push a narrower request above the word
  # threshold. Keep the limiting words even when every other token hits.
  defp preserves_scope?(question, quote) do
    not Regex.match?(@scope, question) or
      Terms.query(question) -- Terms.document(quote) == []
  end

  # A format or a deadline can follow exactly the same preposition
  # as a destination. A path can itself include a format extension.
  @doc "Recognizes a request for a location."
  @spec location?(text :: String.t()) :: boolean()
  def location?(text) do
    Regex.match?(@path, text) or
      Enum.any?(Regex.scan(@place, text), fn [_, phrase] ->
        not Enum.any?([@time, @period, @format], &Regex.match?(&1, phrase))
      end)
  end

  @doc "Recognizes a request about the expected format."
  @spec format?(text :: String.t()) :: boolean()
  def format?(text), do: Regex.match?(@format, text)

  @doc "Recognizes a request about a schedule."
  @spec scheduled?(text :: String.t()) :: boolean()
  def scheduled?(text), do: Regex.match?(@time, text) or Regex.match?(@date, text)

  defp flags(text), do: Regex.scan(@flag, text) |> List.flatten() |> Enum.uniq()

  defp requirements(text) do
    for {request, evidence} <- [
          {@scale, [@length]},
          {@volume, [@level]},
          {@rate, [@ratio]},
          {@schema, [@shape]},
          {@dry, [@dry]},
          {@switch, [@flag, ~r/\b(?:takes?|accepts?|supports?) no (?:flags|options)\b/iu]},
          {@arguments, [@signature]},
          {@output, [@result]},
          {~r/\b(?:formats?|file type)\b/iu, [@format]},
          {~r/\b(?:date|calendar day)\b/iu, [@date]},
          {~r/\bwhen\b/iu, [@time, @date]}
        ],
        Regex.match?(request, text),
        do: evidence
  end
end
