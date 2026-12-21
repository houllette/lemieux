defmodule Lemieux.CLI.ProjectMemory.RequestedFact do
  @moduledoc false

  # Overlap can identify the right *subject* while losing the question.
  # Check the actual approved span, never the key, hint or search metadata.
  # These are vetoes. Passing one cannot make a weak or ambiguous hit win.
  @flag ~r/(?<![\w-])--?[a-zA-Z][\w-]*(?:=[\w.\/-]+)?/u
  @dry ~r/\bdry[ -]?run\b/iu
  @switch ~r/\b(?:flags?|switches|options?)\b/iu
  @arguments ~r/\b(?:arg(?:ument)?s?|params?|parameters?|signature|arity)\b/iu
  @signature ~r/(?:\w+\([^)]*\)|\b(?:takes?|accepts?|expects?|requires?|receives?|arguments?:|parameters?:)\s+(?!(?:any |several |some )?(?:args?|arguments?|parameters?|params?)\b)[\w"'`-]+|\b(?:no|zero|one|two|three|\d+)\s+(?:arguments?|parameters?))/iu
  @output ~r/\b(?:print|emit|return|output|stdout|stderr|display)s?\b/iu
  @result ~r/\b(?:(?:prints?|emits?|returns?|outputs?|displays?|writes?)\s+\S+|(?:stdout|stderr|output|return value)(?:\s+(?:is|contains)|:)\s+\S+)/iu
  @format ~r/\b(?:CSV|TSV|JSONL?|NDJSON|XML|HTML|YAML|TOML|Parquet|PDF|PNG|JPEG|SVG|WebP|WebVTT|FLAC|MP3|MP4|WAV|OGG|AAC|MPEG|ZIP|UTF-?(?:8|16)|CBOR|Protobuf|Avro|Markdown|binary|plain text)\b/iu
  @path ~r/(?:^|[\s'"`])[.~\/\w-]*\/[\w.\/-]+/u
  @place ~r/\b(?:in|into|at|from|on|under|inside|to)\s+(?:the\s+)?[\w-]+(?:\s+[\w-]+){0,3}\s+(?:folder|directory|bucket|device|server|store|queue|notebook|repository|database|office)\b/iu
  @date ~r/\b(?:\d{4}-\d\d-\d\d|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\w*\s+\d{1,2})\b/iu
  @time ~r/\b(?:midnight|noon|[0-2]?\d:\d\d|[ap]m|utc|(?:mon|tues|wednes|thurs|fri|satur|sun)days?)\b/iu

  @spec supported?(row :: map(), question :: String.t()) :: boolean()
  def supported?(row, question) do
    literal = row["kind"] == "decision" and String.downcase(String.trim(question)) == row["key"]
    literal or covered?(question, row["excerpt"])
  end

  @spec covered?(question :: String.t(), quote :: String.t()) :: boolean()
  def covered?(question, quote) do
    flags(question) -- flags(quote) == [] and
      Enum.all?(requirements(question), fn evidence ->
        Enum.any?(evidence, &Regex.match?(&1, quote))
      end)
  end

  defp flags(text), do: Regex.scan(@flag, text) |> List.flatten() |> Enum.uniq()

  defp requirements(text) do
    for {request, evidence} <- [
          {@dry, [@dry]},
          {@switch, [@flag, ~r/\b(?:takes?|accepts?|supports?) no (?:flags|options)\b/iu]},
          {@arguments, [@signature]},
          {@output, [@result]},
          {~r/\b(?:formats?|file type)\b/iu, [@format]},
          {~r/\b(?:where|which directory|what directory|file path|which path|what path|(?:the|which|what) location|location of)\b/iu,
           [@path, @place]},
          {~r/\b(?:date|calendar day)\b/iu, [@date]},
          {~r/\bwhen\b/iu, [@time, @date]}
        ],
        Regex.match?(request, text),
        do: evidence
  end
end
