defmodule Lemieux.Extensions.Continuity.Dependencies do
  @moduledoc false

  alias Lemieux.Entry
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Session.Document

  @spec collect(recent :: [Entry.t()], session_id :: String.t(), captured :: map()) ::
          {:ok, map()} | :error
  def collect(recent, id, captured) do
    with {:ok, local} <- local_refs(recent, id) do
      refs = Map.merge(captured, local, fn _, a, b -> merge(a, b) end)
      {:ok, link_answers(recent, refs)}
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
  defp link_answers(_recent, refs) when map_size(refs) == 0, do: refs

  defp link_answers(recent, refs) do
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
          into: %{},
          do: {request, receipt}

    for %{type: :request, payload: %{"id" => request, "entry_ids" => ids} = snapshot} <- recent,
        answer = answers[request],
        reduce: refs do
      acc ->
        delivered = injected(receipts[request], snapshot)
        dependencies = Enum.reduce(delivered ++ ids, [], &merge(Map.get(refs, &1, []), &2))
        if dependencies == [], do: acc, else: Map.put(acc, answer, dependencies)
    end
  end

  defp injected(receipt, snapshot) do
    if SourceMemory.delivered?(receipt, snapshot),
      do: Enum.map(receipt["sources"], & &1["entry_id"]),
      else: []
  end
end
