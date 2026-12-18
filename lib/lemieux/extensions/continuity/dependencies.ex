defmodule Lemieux.Extensions.Continuity.Dependencies do
  @moduledoc false

  alias Lemieux.Entry
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.Continuity.Redaction
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Session.Document

  @spec collect(recent :: [Entry.t()], session_id :: String.t(), captured :: map()) ::
          {:ok, map()} | :error
  def collect(recent, id, captured) do
    with {:ok, local} <- local_refs(recent, id) do
      {:ok, Map.merge(captured, local, fn _, a, b -> merge(a, b) end)}
    end
  end

  defp merge(:withheld, _), do: :withheld
  defp merge(_, :withheld), do: :withheld
  defp merge(first, second), do: first ++ second

  # The newest checkpoint decides validity. Earlier checkpoints identify
  # retired sources even after pruning has discarded their fingerprints.
  defp local_refs(recent, id) do
    namespace = Storage.namespace(id)

    case Document.read(recent, namespace) do
      {:ok, %{revision: 0}} ->
        {:ok, %{}}

      {:ok, %{value: %{"version" => 1, "slots" => slots}}} when is_map(slots) ->
        now = System.system_time(:second)

        live =
          for {key, %{"active" => %{"session_id" => ^id, "key" => key} = row}} <- slots,
              live?(row, now),
              reduce: %{} do
            acc ->
              ref = row |> Map.take(~w(key entry_id revision)) |> Map.put("store", "session")
              Map.update(acc, row["entry_id"], [ref], &[ref | &1])
          end

        # One entry may support several keys. A remaining key cannot make
        # the other, retired part of that same message visible again.
        refs =
          for %{
                type: :extension_state,
                payload: %{"namespace" => ^namespace, "value" => %{"slots" => old}}
              } <- recent,
              is_map(old),
              {key, %{"active" => %{"entry_id" => source}}} <- old,
              not Enum.any?(Map.get(live, source, []), &(&1["key"] == key)),
              reduce: live do
            acc -> Map.put(acc, source, :withheld)
          end

        {:ok, refs}

      _ ->
        :error
    end
  end

  defp live?(%{"entry_id" => source, "revision" => revision} = row, now)
       when is_binary(source) and is_binary(revision) do
    expires = row["expires_at"]
    is_nil(expires) or (is_integer(expires) and expires > now)
  end

  defp live?(_, _), do: false

  # A record call can repeat the approved quote in its arguments and the
  # assistant may echo it again in prose. Follow the request that actually
  # produced each answer. Matching words would miss paraphrases. Never treat
  # the derived answer itself as a new citation.
  @spec link_answers(recent :: [Entry.t()], refs :: map(), summaries :: map()) ::
          map()
  def link_answers(recent, refs, summaries) do
    cut = Enum.find(recent, &(&1.type == :compaction))
    boundary = cut && cut.payload["to"]
    tail = Enum.take_while(recent, &(&1.type != :fork and &1.id != boundary))

    answers =
      for %{type: :assistant, id: id, payload: %{"request_id" => request}} <- tail,
          into: %{},
          do: {request, id}

    receipts =
      for %{
            type: :extension_state,
            payload: %{"value" => %{"request_id" => request, "sources" => [_ | _]} = receipt}
          } <- tail,
          reduce: %{} do
        acc -> Map.update(acc, request, [receipt], &[receipt | &1])
      end

    entries = Map.new(tail, &{&1.id, &1})
    inputs = %{answers: answers, receipts: receipts, entries: entries}
    # A retained answer may predate the most recent cut. Use the summary in
    # effect at its own dispatch, including any inherited revisions.
    {linked, _} =
      recent
      |> Enum.reverse()
      |> Enum.reduce({refs, nil}, fn
        %{type: :compaction, payload: cut}, {acc, _} ->
          {acc, cut}

        %{type: :fork}, {acc, _} ->
          {acc, nil}

        %{type: :request, payload: request}, {acc, cut} ->
          {link(request, acc, cut, inputs, summaries), cut}

        _, acc ->
          acc
      end)

    linked
  end

  defp link(%{"id" => id, "entry_ids" => ids} = snapshot, refs, cut, inputs, summaries) do
    if answer = inputs.answers[id] do
      summary = from_summary(snapshot, cut, summaries)
      delivered = injected(Map.get(inputs.receipts, id, []), snapshot)

      sources =
        Enum.reduce(delivered ++ ids, summary, fn source, acc ->
          merge(visible(refs[source], inputs.entries[source], snapshot), acc)
        end)

      attach(refs, answer, sources)
    else
      refs
    end
  end

  defp link(_, refs, _, _, _), do: refs

  defp attach(refs, _, []), do: refs
  defp attach(refs, id, :withheld), do: Map.put(refs, id, :withheld)
  defp attach(refs, id, sources), do: Map.put(refs, id, Enum.uniq(sources))

  defp visible(nil, _, _), do: []

  defp visible(refs, entry, snapshot) do
    if Redaction.confirmed?(entry, snapshot), do: [], else: refs
  end

  defp from_summary(_, nil, _), do: []

  defp from_summary(snapshot, cut, summaries) do
    # With digest-only request retention, absence of the summary cannot be
    # proved. Keep its dependencies conservatively.
    if is_nil(snapshot["system"]) or
         (is_binary(cut["summary"]) and String.contains?(snapshot["system"], cut["summary"])),
       do: Map.get(summaries, cut["request_id"], :withheld),
       else: []
  end

  defp injected(receipts, snapshot) do
    for receipt <- receipts,
        SourceMemory.delivered?(receipt, snapshot),
        %{"entry_id" => id} <- receipt["sources"],
        do: id
  end
end
