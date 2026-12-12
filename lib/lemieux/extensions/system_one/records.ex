defmodule Lemieux.Extensions.SystemOne.Records do
  @moduledoc """
  Verified records from explicitly authorized sources. A host that already
  has the text can call `resolve/4` on an idle root session. Success needs
  no generation. On `:skip`, keep the original material for ordinary reasoning.

  To use completed reads in `Lemieux.Extensions.coding/3`, supply
  `systemone_inference: [records: policy]`. The trusted policy receives the
  current authored goal and the paths of the complete built-in reads in tool-call order.
  Return `:skip` or `{:ok, fields, options}` to authorize **all** those sources.
  Check the task, paths and completeness of the set, including later corrections,
  before granting access. No files are opened here. Only verified fields can
  shorten the request. Reads below 2,000 combined bytes stay as they are
  to avoid a second call with little room to save. The ordinary generator
  still answers and the transcript
  retains the reads. Rejection leaves the original evidence in place.

  Field specifications follow `Lemieux.Extensions.SystemOne.Extraction.ask/4`.
  The host supplies these options.

    * `:parse` optionally maps `(sources, fields)` to a map of known fields.
      Each value is `{source_id, literal, [start, stop]}`. Use `%{}` when
      none are known. Offsets count Unicode code points from zero, excluding
      the end. For reads they refer to the numbered output.
    * `:extractor` contains independent `Extraction.ask/4` options. Only
      unresolved fields and the approved texts joined by two newlines can
      be sent. No path, goal or generation credentials are added.
    * `:verify` must independently check `(sources, record)` and return exactly
      `true`. Check the subject, ordering, completeness and contradictions
      across sources. A valid substring can belong to a different record.
      A field never approves an action.

  Callbacks are trusted host code. They must return promptly and decline
  ambiguous data. A schema by itself grants no access to any source.
  """

  alias Lemieux.{Entry, Request, RequestSnapshot, Session}
  alias Lemieux.Extensions.SystemOne.{Decision, Evidence, Extraction}

  @type sources :: [{String.t(), String.t()}]
  @type result :: %{
          String.t() => %{
            source_id: String.t(),
            sha256: String.t(),
            span: [non_neg_integer()],
            value: String.t() | integer()
          }
        }

  @doc """
  Check one to eight ordered `{id, text}` pairs, up to 16,000 bytes in total
  including separators. The caller owns the operation and its lifetime.
  The session accounts for any extraction under the ordinary spending limits.
  Never run concurrently with a prompt on the same session.
  """
  @spec resolve(
          session :: GenServer.server(),
          sources :: sources(),
          fields :: map(),
          opts :: keyword()
        ) ::
          {:ok, result()} | :skip
  def resolve(session, sources, fields, opts) do
    with %{status: :idle, id: id} <- Session.info(session),
         %{root_session_id: ^id, job_budget: budget} <- Session.delegation_context(session) do
      ctx = %{session: session, session_id: id, root_session_id: id, job_budget: budget}
      resolve_record(ctx, sources, fields, opts)
    else
      _ -> :skip
    end
  end

  defp resolve_record(ctx, sources, fields, opts) do
    with true <- valid?(sources, opts),
         text = Enum.map_join(sources, "\n\n", &elem(&1, 1)),
         true <- Extraction.valid_input?(text, fields),
         parse = Keyword.get(opts, :parse, fn _, _ -> %{} end),
         {:ok, local} <- parsed(parse.(sources, fields), sources, fields),
         missing = Map.drop(fields, Map.keys(local)),
         {:ok, rest} <- complete(ctx, sources, text, missing, opts[:extractor]),
         record = Map.merge(local, rest),
         true <- opts[:verify].(sources, record) do
      Decision.observe(ctx, :records, :verified, %{fields: map_size(record)})
      {:ok, record}
    else
      _ ->
        Decision.observe(ctx, :records, :fallback)
        :skip
    end
  end

  defp valid?(sources, opts) do
    Keyword.keyword?(opts) and Keyword.drop(opts, [:verify, :parse, :extractor]) == [] and
      is_function(opts[:verify], 2) and
      (not Keyword.has_key?(opts, :parse) or is_function(opts[:parse], 2)) and
      is_list(sources) and length(sources) in 1..8 and Enum.all?(sources, &source?/1) and
      length(Enum.uniq_by(sources, &elem(&1, 0))) == length(sources)
  end

  defp source?({id, text})
       when is_binary(id) and byte_size(id) in 1..1024 and is_binary(text) and
              byte_size(text) in 1..16_000,
       do: String.valid?(id) and String.valid?(text)

  defp source?(_), do: false

  defp parsed(values, sources, fields) when is_map(values) do
    for {key, {id, value, span}} <- values,
        %{"type" => type} <- [fields[key]],
        {^id, text} <- [List.keyfind(sources, id, 0)],
        {:span, ^value, ^span} <- [Extraction.candidate(text, type, value, span)],
        into: %{} do
      {key, field(id, text, value, span)}
    end
    |> complete_map(values)
  end

  defp parsed(_, _, _), do: :skip

  defp complete(_, _, _, fields, _) when map_size(fields) == 0, do: {:ok, %{}}

  defp complete(ctx, sources, text, fields, extractor) do
    with true <- Keyword.keyword?(extractor),
         {:ok, values} <- Extraction.ask(ctx, text, fields, extractor) do
      offsets = offsets(sources)

      for {key, {:span, value, [i, j]}} <- values,
          {id, source, start, stop} <- offsets,
          i >= start and j <= stop,
          into: %{} do
        {key, field(id, source, value, [i - start, j - start])}
      end
      |> complete_map(fields)
    else
      _ -> :skip
    end
  end

  defp offsets(sources) do
    {ranges, _} =
      Enum.map_reduce(sources, 0, fn {id, source}, start ->
        stop = start + length(String.codepoints(source))
        {{id, source, start, stop}, stop + 2}
      end)

    ranges
  end

  defp complete_map(record, expected) when map_size(record) == map_size(expected),
    do: {:ok, record}

  defp complete_map(_, _), do: :skip

  defp field(id, text, value, span) do
    sha = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
    %{source_id: id, sha256: sha, span: span, value: value}
  end

  @doc false
  @spec project(Request.t(), Entry.t(), [Entry.t()], map(), function() | nil) ::
          :pass | {Request.t(), [map()]}
  def project(_, _, _, _, nil), do: :pass
  def project(_, _, _, %{retry: note}, _) when not is_nil(note), do: :pass

  def project(request, user, active, context, policy) do
    # Do not quietly drop a later amendment, a failed read, or a window
    # from the set the policy is being asked to authorize.
    with [%Entry{type: :tool_result} | _] <- Enum.reverse(active),
         reads when length(reads) in 1..8 <- Evidence.reads(request, active, context),
         ^reads <- Enum.filter(active, &(&1.type == :tool_result)),
         {:ok, reads} <- in_call_order(reads, active),
         sources = Enum.map(reads, &{&1.payload["arguments"]["path"], &1.payload["output"]}),
         true <- Enum.reduce(sources, 0, fn {_, text}, sum -> sum + byte_size(text) end) >= 2_000,
         {:ok, fields, opts} <- policy.(user.payload["text"], Enum.map(sources, &elem(&1, 0))) do
      case resolve_record(context, sources, fields, opts) do
        {:ok, record} -> project_fields(request, reads, record)
        :skip -> {request, []}
      end
    else
      _ -> :pass
    end
  end

  # Parallel tools may finish in any order. Neither an accidental completion
  # order nor a duplicate call identifier can determine the active record.
  defp in_call_order(reads, active) do
    ids =
      for %Entry{type: :assistant, payload: %{"tool_calls" => calls}} <- active,
          is_list(calls),
          call <- calls,
          do: call["id"]

    results = Map.new(reads, &{&1.payload["call_id"], &1})

    if length(reads) == map_size(results) and Enum.sort(ids) == Enum.sort(Map.keys(results)),
      do: {:ok, Enum.map(ids, &Map.fetch!(results, &1))},
      else: :skip
  end

  defp project_fields(request, reads, record) do
    changes =
      for entry <- reads,
          path = entry.payload["arguments"]["path"],
          fields = Map.filter(record, fn {_, field} -> field.source_id == path end),
          output =
            "[Verified fields for this question. Other text omitted. Read again to expand.]\n" <>
              JSON.encode!(Map.new(fields, fn {k, v} -> {k, Map.take(v, [:value, :span])} end)),
          byte_size(output) < byte_size(entry.payload["output"]) do
        view = put_in(entry.payload["output"], output)

        report = %{
          "id" => entry.id,
          "method" => "record",
          "source_digest" => RequestSnapshot.entry_digest(entry),
          "view_digest" => RequestSnapshot.entry_digest(view),
          "source_bytes" => byte_size(entry.payload["output"]),
          "view_bytes" => byte_size(output)
        }

        {entry.id, {view, report}}
      end

    saved =
      Enum.reduce(changes, 0, fn {_, {_, row}}, acc ->
        acc + row["source_bytes"] - row["view_bytes"]
      end)

    if saved >= 2_000, do: Evidence.apply_views(request, changes), else: {request, []}
  end
end
