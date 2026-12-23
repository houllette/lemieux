defmodule Lemieux.Extensions.Continuity.Dependencies do
  @moduledoc false

  alias Lemieux.Entry
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.Continuity.Redaction
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Memory
  alias Lemieux.Memory.Episodes.Evidence
  alias Lemieux.Session.Document

  @doc "Collects continuity dependencies from recent entries and captured sources."
  @spec collect(recent :: [Entry.t()], session_id :: String.t(), captured :: map()) ::
          {:ok, map()} | :error
  def collect(recent, id, captured) do
    with {:ok, local} <- local_refs(recent, id) do
      {:ok, combine(captured, local)}
    end
  end

  @doc "Combines two sets of continuity references."
  @spec combine(left :: map(), right :: map()) :: map()
  def combine(left, right), do: Map.merge(left, right, fn _, a, b -> merge(a, b) end)

  defp merge(:withheld, _), do: :withheld
  defp merge(_, :withheld), do: :withheld
  defp merge(first, second), do: first ++ second

  # The durable grant can retire one key without retiring all the others.
  # Recheck exact live revisions under that grant. An empty slot after a
  # withdrawal must still identify the affected original and its answers.
  @doc "Adds the project claims that must be checked for this view."
  @spec project(refs :: map(), checks :: {Memory.t(), [map()]} | nil) :: map()
  def project(refs, nil), do: refs

  def project(refs, {memory, claims}) do
    Enum.reduce(claims, refs, fn claim, acc ->
      ref = check_project(memory, claim)
      Map.update(acc, claim["entry_id"], ref, &merge(&1, ref))
    end)
  end

  @doc "Rechecks a project claim and withholds it when the source cannot be confirmed."
  @spec check_project(memory :: Memory.t(), claim :: map()) :: [map()] | :withheld
  def check_project(memory, %{"key" => key, "entry_id" => id} = claim) do
    with {:ok, [%{"entry_id" => ^id, "revision" => revision} = row]} <-
           Memory.recall(memory, [key]),
         true <- claim["session_id"] in [nil, row["session_id"]],
         true <- claim["revision"] in [nil, revision] do
      [
        Map.merge(Map.take(claim, ~w(key entry_id)), %{
          "store" => "project",
          "scope" => Memory.scope(memory),
          "revision" => revision
        })
      ]
    else
      _ -> :withheld
    end
  end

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
  @doc "Links recent answers to their referenced sources under the current grant."
  @spec link_answers(
          recent :: [Entry.t()],
          refs :: map(),
          summaries :: map(),
          grant :: String.t()
        ) :: map()
  def link_answers(recent, refs, summaries, grant) do
    # A retained answer can contain another answer from before the cut.
    # Follow those earlier requests back to the last clear or fork, even
    # when only the first answer saw the injected citation.
    answers =
      for %{type: :assistant, id: id, payload: %{"request_id" => request}} <- recent,
          into: %{},
          do: {request, id}

    entries =
      for %{type: type} = entry <- recent,
          type in [:user, :assistant, :tool_result],
          into: %{},
          do: {entry.id, entry}

    inputs = %{
      answers: answers,
      receipts: receipts(recent, answers),
      entries: entries,
      grant: grant
    }

    # A retained answer may predate the most recent cut. Use the summary in
    # effect at its own dispatch, including any inherited revisions.
    {linked, _} =
      recent
      |> Enum.reverse()
      |> Enum.reduce({refs, nil}, fn
        %{type: :compaction, payload: cut}, {acc, _} ->
          {acc, cut}

        %{type: :request, payload: request}, {acc, cut} ->
          {link(request, acc, cut, inputs, summaries), cut}

        _, acc ->
          acc
      end)

    linked
  end

  # An injected message is request-local and can reuse its ID on a retry.
  # Bind it to the actual dispatch, even if a cut split the receipt from the
  # answer. An already visible source is checked directly by entry ID.
  defp receipts(recent, answers) do
    for %{
          type: :extension_state,
          payload: %{
            "value" =>
              %{
                "request_id" => id,
                "context_entry_id" => entry,
                "sources" => [%{"entry_id" => _} | _]
              } = receipt
          }
        } <- recent,
        is_binary(entry) and Map.has_key?(answers, id),
        into: %{},
        do: {{id, entry}, receipt}
  end

  defp link(%{"id" => id, "entry_ids" => ids} = snapshot, refs, cut, inputs, summaries) do
    if answer = inputs.answers[id] do
      summary = from_summary(snapshot, cut, summaries)

      sources =
        Enum.reduce(ids, summary, fn source, acc ->
          merge(dependency(inputs, refs, source, snapshot), acc)
        end)

      attach(refs, answer, sources)
    else
      refs
    end
  end

  defp link(_, refs, _, _, _), do: refs

  defp attach(refs, _, []), do: refs
  defp attach(refs, id, :withheld), do: Map.put(refs, id, :withheld)

  defp attach(refs, id, sources),
    do: Map.update(refs, id, Enum.uniq(sources), &attach_existing(&1, sources))

  defp attach_existing(:withheld, _), do: :withheld
  defp attach_existing(existing, sources), do: Enum.uniq(existing ++ sources)

  defp dependency(inputs, refs, source, snapshot) do
    case inputs.receipts[{snapshot["id"], source}] do
      nil ->
        visible(refs[source], inputs.entries[source], snapshot)

      receipt ->
        if receipt["grant_sha256"] == inputs.grant and SourceMemory.delivered?(receipt, snapshot),
          do: cited(refs, receipt["sources"]),
          else: :withheld
    end
  end

  defp visible(nil, _, _), do: []

  defp visible(refs, entry, snapshot) do
    if Redaction.confirmed?(entry, snapshot), do: [], else: refs
  end

  defp from_summary(_, nil, _), do: []
  defp from_summary(_, %{"summary" => nil}, _), do: []

  # A custom strategy can reformat a summary, and digest-only retention
  # omits the system text entirely. Only an explicit absence at projection
  # proves the answer was independent. Treat older snapshots conservatively.
  defp from_summary(%{"summary_supplied" => false}, _, _), do: []

  defp from_summary(_, cut, summaries),
    do: Map.get(summaries, cut["request_id"], :withheld)

  @doc "Resolves citations or withholds the result when a dependency is unavailable."
  @spec cited(refs :: map(), rows :: [map()]) :: [map()] | :withheld
  def cited(_, []), do: :withheld

  def cited(refs, rows) do
    Enum.reduce_while(rows, [], fn row, acc ->
      case current(refs, row) do
        nil -> {:halt, :withheld}
        ref -> {:cont, [ref | acc]}
      end
    end)
  end

  @doc "Checks whether a reference is accounted for in the dependency set."
  @spec known?(refs :: map(), ref :: term()) :: boolean()
  def known?(refs, %{"kind" => "episode", "key" => key, "entry_id" => id} = ref),
    do: ref in List.wrap(refs[{:episode, key}]) or ref in List.wrap(refs[id])

  def known?(refs, %{"entry_id" => id} = ref), do: ref in List.wrap(refs[id])
  def known?(_, _), do: false

  defp current(refs, %{"kind" => "episode"} = row) do
    ref = Evidence.ref(row)
    if known?(refs, ref), do: ref
  end

  defp current(refs, %{"entry_id" => id, "key" => key, "revision" => revision}) do
    Enum.find(List.wrap(refs[id]), &match?(%{"key" => ^key, "revision" => ^revision}, &1))
  end

  defp current(_, _), do: nil
end
