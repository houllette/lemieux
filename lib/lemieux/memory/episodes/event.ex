defmodule Lemieux.Memory.Episodes.Event do
  @moduledoc false

  alias Lemieux.{Contract, Entry}
  alias Lemieux.Extensions.SourceMemory.Index

  @fields [:id, :task, :tags, :related, :outcome, :expires_at, :supersedes]
  @span_fields [:kind, :excerpt, :range, :locator, :workspace_revision]
  @kinds [:decision, :dialogue, :observation, :outcome]

  @doc "Builds a validated episode event from policy, attributes and source entries."
  @spec build(policy :: map(), attrs :: map(), sources :: list()) ::
          {:ok, map()} | {:error, :invalid_episode}
  def build(policy, %{id: id} = attrs, sources) when length(sources) in 1..8 do
    parents = Map.get(attrs, :supersedes, [])

    with true <- valid_attrs?(attrs) and digests?(parents),
         {:ok, spans} <- spans(policy, sources),
         true <- distinct?(spans) do
      times = Enum.map(spans, & &1["time"])

      episode = %{
        "id" => id,
        "task" => attrs[:task],
        "tags" => Map.get(attrs, :tags, []),
        "related" => Map.get(attrs, :related, []),
        "outcome" => attrs[:outcome],
        "from" => Enum.min(times),
        "to" => Enum.max(times),
        "expires_at" => attrs[:expires_at],
        "supersedes" => Enum.sort(parents),
        "sources" => spans
      }

      {:ok, Map.put(episode, "revision", Contract.digest(episode))}
    else
      _ -> {:error, :invalid_episode}
    end
  end

  def build(_, _, _), do: {:error, :invalid_episode}

  defp valid_attrs?(attrs) do
    Map.keys(attrs) -- @fields == [] and id?(attrs.id) and optional_id?(attrs[:task]) and
      optional_id?(attrs[:outcome]) and ids?(Map.get(attrs, :tags, [])) and
      ids?(Map.get(attrs, :related, [])) and
      (is_nil(attrs[:expires_at]) or seconds?(attrs[:expires_at]))
  end

  defp spans(policy, sources) do
    spans = Enum.map(sources, &source(policy, &1))
    if Enum.all?(spans, &is_map/1), do: {:ok, spans}, else: :error
  end

  # An immutable entry has one digest, even if the host selected several
  # different ranges within it. Reject a batch that names the same span twice.
  defp distinct?(spans) do
    identity = fn row -> {row["session_id"], row["entry_id"]} end

    Enum.uniq_by(spans, &{identity.(&1), &1["range"]}) == spans and
      Enum.all?(Enum.group_by(spans, identity), fn {_, claims} ->
        length(Enum.uniq_by(claims, & &1["source_revision"])) == 1
      end)
  end

  defp source(policy, {origin, %Entry{} = entry, attrs, position})
       when position in 0..9_223_372_036_854_775_807 do
    # Older unlinked transcripts stored zero on every entry. The cursor
    # uses physical order while the citation still hashes the original.
    if span = source(policy, {origin, entry, attrs}), do: Map.put(span, "position", position)
  end

  defp source(
         policy,
         {origin, %Entry{at: %DateTime{}} = entry, %{kind: kind, excerpt: text} = attrs}
       )
       when kind in @kinds do
    with true <- id?(origin) and id?(entry.id) and entry.seq in 0..9_223_372_036_854_775_807,
         true <- Map.keys(attrs) -- @span_fields == [] and optional_id?(attrs[:locator]),
         true <- optional_id?(attrs[:workspace_revision]) and eligible?(entry, policy),
         {:ok, author, range} <- span(entry, kind, attrs) do
      %{
        "session_id" => origin,
        "entry_id" => entry.id,
        "position" => entry.seq,
        "source_revision" => Contract.sha256(Entry.encode!(entry)),
        "time" => DateTime.to_unix(entry.at),
        "occurred_at" => DateTime.to_iso8601(entry.at),
        "event" => Atom.to_string(kind),
        "attribution" => author,
        "range" => range,
        "locator" => attrs[:locator],
        "tool" => if(author == "tool", do: entry.payload["name"]),
        "source_workspace" => attrs[:workspace_revision],
        "excerpt" => :binary.copy(text)
      }
    else
      _ -> nil
    end
  end

  defp source(_, _), do: nil

  @doc "Checks whether the policy permits capturing a transcript entry."
  @spec eligible?(entry :: Entry.t(), policy :: map()) :: boolean()
  def eligible?(entry, policy) do
    original?(entry, policy.tools) and (not policy.external or canonical?(entry))
  end

  defp original?(%{meta: %{"played" => false}}, _), do: false
  defp original?(%{payload: %{"played" => false}}, _), do: false
  defp original?(%{payload: %{"metadata" => %{"evidence_origin" => "derived"}}}, _), do: false

  defp original?(%{type: :assistant, meta: meta, payload: payload}, _) do
    meta["synthetic"] in [nil, false] and meta["canonical"] != false and
      meta["attribution"] in [nil, "assistant"] and is_nil(payload["source"])
  end

  defp original?(%{type: :tool_result} = entry, tools),
    do: Index.eligible?(entry) and entry.payload["name"] in tools

  defp original?(entry, _), do: Index.eligible?(entry)

  defp canonical?(%{
         type: :user,
         meta: %{"canonical" => true, "attribution" => "user", "authored_ranges" => [_ | _]}
       }),
       do: true

  defp canonical?(%{type: :tool_result, meta: %{"canonical" => true, "attribution" => "tool"}}),
    do: true

  defp canonical?(%{
         type: :assistant,
         meta: %{"canonical" => true, "attribution" => "assistant", "played" => true}
       }),
       do: true

  defp canonical?(_), do: false

  defp span(%{type: :user} = entry, kind, attrs) when kind in [:decision, :dialogue],
    do: locate(entry, attrs, "user")

  defp span(%{type: :tool_result} = entry, kind, attrs) when kind in [:observation, :outcome] do
    if id?(attrs[:workspace_revision]), do: locate(entry, attrs, "tool")
  end

  # Preserve the actual assistant turn and its digest. A concatenation of
  # separate text blocks would give the resulting quote a fictitious offset.
  defp span(%{type: :assistant} = entry, :dialogue, attrs),
    do: locate(entry, attrs, "assistant")

  defp span(_, _, _), do: nil

  defp locate(entry, attrs, author) do
    case Index.span(attrs.excerpt, entry, attrs[:range]) do
      nil -> nil
      range -> {:ok, author, range}
    end
  end

  @doc "Checks an episode identifier against the supported format."
  @spec id?(value :: term()) :: boolean()
  def id?(s),
    do: is_binary(s) and byte_size(s) in 1..256 and String.valid?(s) and String.trim(s) != ""

  @doc "Accepts an absent identifier or a valid episode identifier."
  @spec optional_id?(value :: term()) :: boolean()
  def optional_id?(s), do: is_nil(s) or id?(s)

  @doc "Checks the representation of an episode digest."
  @spec digest?(value :: term()) :: boolean()
  def digest?(s),
    do: is_binary(s) and byte_size(s) == 64 and Regex.match?(~r/\A[a-f0-9]{64}\z/, s)

  @doc "Validates a collection of episode identifiers."
  @spec ids?(values :: term()) :: boolean()
  def ids?(values) when length(values) <= 16,
    do: Enum.uniq(values) == values and Enum.all?(values, &id?/1)

  def ids?(_), do: false

  defp digests?(values) when length(values) <= 8,
    do: Enum.uniq(values) == values and Enum.all?(values, &digest?/1)

  defp digests?(_), do: false

  @doc "Checks whether a value represents a supported timestamp in seconds."
  @spec seconds?(value :: term()) :: boolean()
  def seconds?(n), do: n in -62_167_219_200..253_402_300_799
end
