defmodule Lemieux.Transcript.Dedup do
  @moduledoc """
  Writes each large repeated value of a transcript once, and reads it back
  whole.

  ## Why

  Every request records what it sent: the system prompt, the tool schemas and
  the tool catalog. Measured on a real session, that audit record was about
  92% of the transcript — twenty requests carried three distinct system
  prompts and two distinct catalogs, written out in full twenty times, plus a
  harness snapshot repeating the tool descriptors beside each one. Resume,
  fork and every display that reads the file paid for all of it.

  ## How

  `compact/2` replaces a large field whose exact value was already written
  earlier in the same transcript with `%{"$sha256" => digest}`. The first
  occurrence stays whole, in the file, so a transcript stays one
  self-contained file that can be copied anywhere. `expand/1` walks entries in
  order and puts every value back; whoever reads a transcript through
  `Lemieux.Store.JSONL`, a resumed session or `Lemieux.Transcript.expand/1`
  sees exactly the payloads that were built. Nothing outside the stored line
  changes: digests over a payload (`Lemieux.RequestSnapshot.verify/1`) are
  over the whole value, as before.

  A compacted entry is written at schema version #{5} (see
  `Lemieux.Entry`): a reference is a change of a field's meaning, and a build
  that cannot resolve one must refuse the line rather than hand a map to
  code expecting a system prompt. Expanded entries read back at the
  version they were built with.

  Only the fields listed here are candidates, and only above
  #{1_024} bytes of JSON: small values cost less than their references.
  """

  alias Lemieux.Entry

  @fields %{
    request: ~w(system tools catalog),
    session: ~w(system),
    harness_snapshot: ~w(tools extensions)
  }

  @min_bytes 1_024
  @ref_key "$sha256"

  # The version an expanded entry reads back as. Compaction only ever touches
  # the ordinary vocabulary, which is written at version 2.
  @expanded_version 2

  @typedoc "Digests of every compactable value already written in full."
  @type seen :: MapSet.t({boolean(), String.t()})

  @doc "The digests written in full by `entries`, which must be expanded."
  @spec seen(entries :: [Entry.t()]) :: seen()
  def seen(entries) when is_list(entries) do
    Enum.reduce(entries, MapSet.new(), fn entry, seen ->
      entry
      |> candidates()
      |> Enum.reduce(seen, fn {_field, key}, seen -> MapSet.put(seen, key) end)
    end)
  end

  @doc """
  The form of `entry` to write, given the digests already written in full.

  Returns the entry unchanged, apart from its version, when nothing it holds
  was written before; the returned `seen` includes what it now writes.
  """
  @spec compact(entry :: Entry.t(), seen :: seen()) :: {Entry.t(), seen()}
  def compact(%Entry{} = entry, seen) do
    {payload, seen, compacted?} =
      entry
      |> candidates()
      |> Enum.reduce({entry.payload, seen, false}, fn {field, {_, digest} = key},
                                                      {payload, seen, any?} ->
        if entry.v == @expanded_version and reusable?(seen, key),
          do: {Map.put(payload, field, %{@ref_key => digest}), seen, true},
          else: {payload, MapSet.put(seen, key), any?}
      end)

    if compacted?,
      do: {%{entry | payload: payload, v: Entry.compacted_version()}, seen},
      else: {entry, seen}
  end

  # Version 5 hashes raw strings but JSON-encodes other values. A prompt
  # quoting the catalog verbatim shares its hash. Older readers resolve
  # by hash alone, so keep both representations inline once they collide.
  defp reusable?(seen, {text?, digest} = key),
    do: MapSet.member?(seen, key) and not MapSet.member?(seen, {not text?, digest})

  @doc "Compacts a whole run of entries written together, oldest first."
  @spec compact_all(entries :: [Entry.t()]) :: [Entry.t()]
  def compact_all(entries) when is_list(entries) do
    {compacted, _seen} = Enum.map_reduce(entries, MapSet.new(), &compact/2)
    compacted
  end

  @doc """
  Puts every referenced value back, in append order.

  A reference whose value never appeared earlier is left as it is: it means
  lines were lost, and hiding that would be worse than showing it. Entries
  with nothing to expand come back untouched, so this is cheap on a
  transcript written before compaction existed.
  """
  @spec expand(entries :: [Entry.t()]) :: [Entry.t()]
  def expand(entries) when is_list(entries) do
    {expanded, _status} = expand_history(entries)
    expanded
  end

  @doc "Expands a history for consumers that require complete snapshots."
  @spec expand_checked(entries :: [Entry.t()]) ::
          {:ok, [Entry.t()]} | {:error, {:unresolved_reference, String.t(), String.t()}}
  def expand_checked(entries) do
    case expand_history(entries) do
      {expanded, nil} -> {:ok, expanded}
      {_, reason} -> {:error, reason}
    end
  end

  defp expand_history(entries) do
    if Enum.any?(entries, &(&1.v == Entry.compacted_version())) do
      {expanded, {_table, status}} = Enum.map_reduce(entries, {%{}, nil}, &expand_entry/2)
      {expanded, status}
    else
      {entries, nil}
    end
  end

  defp expand_entry(%Entry{type: type} = entry, {table, prior_error})
       when is_map_key(@fields, type) do
    compacted? = entry.v == Entry.compacted_version()

    {entry, table, error} =
      @fields
      |> Map.fetch!(type)
      |> Enum.reduce({entry, table, nil}, &expand_field(&1, &2, compacted?))

    # An unresolved reference still means version 5, even if a host passes
    # the result of permissive inspection on to a strict reader later.
    entry = if compacted? and is_nil(error), do: %{entry | v: @expanded_version}, else: entry
    {entry, {table, prior_error || error}}
  end

  defp expand_entry(entry, state), do: {entry, state}

  defp expand_field(field, {entry, table, error}, compacted?) do
    case Map.get(entry.payload, field) do
      %{@ref_key => digest} = ref when compacted? and map_size(ref) == 1 ->
        case restore(field, Map.get(table, digest), ref) do
          ^ref -> {entry, table, error || {:unresolved_reference, entry.id, field}}
          value -> {%{entry | payload: Map.put(entry.payload, field, value)}, table, error}
        end

      value ->
        {entry, remember(table, value), error}
    end
  end

  # Recover an old v5 cross-type reference from the exact bytes it
  # identified. Only system text is raw. All other target fields are JSON
  # collections, so never substitute an arbitrary string for a collection.
  defp restore(_field, nil, reference), do: reference
  defp restore("system", value, _) when is_binary(value), do: value
  defp restore("system", value, _), do: JSON.encode!(value)

  defp restore(_field, value, reference) when is_binary(value) do
    case JSON.decode(value) do
      {:ok, parsed} when is_map(parsed) or is_list(parsed) ->
        if JSON.encode!(parsed) == value, do: parsed, else: reference

      _ ->
        reference
    end
  end

  defp restore(_field, value, _), do: value

  defp remember(table, value) do
    case key(value) do
      nil -> table
      {_, digest} -> Map.put_new(table, digest, value)
    end
  end

  # The fields of `entry` large enough to be worth a reference, whole values
  # only: a reference inside a reference-able value would make one field's
  # meaning depend on another's.
  defp candidates(%Entry{type: type, payload: payload}) when is_map_key(@fields, type) do
    @fields
    |> Map.fetch!(type)
    |> Enum.flat_map(&candidate(&1, Map.get(payload, &1)))
  end

  defp candidates(_entry), do: []

  defp candidate(_field, %{@ref_key => _digest}), do: []

  defp candidate(field, value) do
    case key(value) do
      nil -> []
      key -> [{field, key}]
    end
  end

  defp key(nil), do: nil
  defp key(value) when is_binary(value), do: key(true, value)
  defp key(value), do: key(false, JSON.encode!(value))

  defp key(text?, bytes) when byte_size(bytes) >= @min_bytes,
    do: {text?, :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)}

  defp key(_, _), do: nil
end
