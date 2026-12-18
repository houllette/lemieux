defmodule Lemieux.Extensions.Continuity.Projection do
  @moduledoc false

  alias Lemieux.{Contract, Entry, RequestSnapshot}
  alias Lemieux.Extensions.Continuity.{Dependencies, Redaction}
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Extensions.SourceMemory.Capture
  alias Lemieux.RepositoryContext.Worker

  @max_sources 128
  @version 1

  @type t :: %{
          refs: map(),
          grant: String.t() | nil,
          previous: map() | nil,
          model: String.t(),
          prompt: String.t() | nil
        }

  # Compaction callbacks execute in the session. Only the authorization
  # function and scalar identifiers cross the worker boundary. In particular
  # Memory.list/1 here would try to call the session that is waiting for us.
  @spec new(policy :: map(), entries :: [Entry.t()], context :: map()) :: t()
  def new(policy, entries, context) do
    recent = Enum.reverse(entries)
    prompt = Enum.find(recent, &(&1.type == :user))

    base = %{
      refs: %{},
      grant: nil,
      previous: nil,
      model: context.model,
      prompt: prompt && prompt.id
    }

    with {:ok, {:ok, grant, captured}} <- authorized(policy, context),
         {:ok, refs} <- Dependencies.collect(recent, context.session_id, captured) do
      view = %{base | refs: refs, grant: grant}
      {previous, summaries} = history(entries, view)
      refs = link_results(recent, view)
      linked = Dependencies.link_answers(recent, refs, summaries)
      %{view | refs: linked, previous: previous}
    else
      _unavailable -> base
    end
  end

  defp authorized(policy, %{session_id: id, through: through}) do
    %{capture: capture, authorize: authorize, timeout_ms: timeout} = policy

    Worker.run(
      fn ->
        with {:ok, scope, epoch, revision} = binding <- authorize.(id),
             true <- SourceMemory.valid_grant?(binding),
             {:ok, refs} <- captured(capture, id, through, scope, revision) do
          grant = Contract.sha256(JSON.encode!([id, scope, epoch, not is_nil(capture)]))
          {:ok, grant, refs}
        else
          _ -> :unavailable
        end
      end,
      timeout
    )
  end

  defp captured(nil, _, _, _, _), do: {:ok, %{}}

  defp captured(worker, id, through, scope, revision),
    do: Capture.references(worker, id, through, scope, revision)

  # Validate the chain in commit order. A new, independent summary after a
  # refusal can start again. A summary claiming a parent has to carry every
  # dependency of that immediately preceding, verified cut.
  defp history(entries, view) do
    requests =
      for %{type: :request, payload: %{"kind" => "compaction", "id" => id} = request} <- entries,
          into: %{},
          do: {id, request}

    Enum.reduce(entries, {nil, %{}}, fn
      %{type: :fork}, _ ->
        {nil, %{}}

      %{type: :compaction, payload: cut}, {previous, summaries} ->
        check_cut(cut, view, requests[cut["request_id"]], previous, summaries)

      _, acc ->
        acc
    end)
  end

  defp check_cut(cut, view, request, previous, summaries) do
    manifest = cut["provenance"]

    if is_binary(cut["summary"]) and is_binary(cut["from"]) and is_binary(cut["to"]) and
         Contract.verify_digest(cut, "provenance_sha256") == :ok and
         valid_manifest?(manifest, view) and inherited?(manifest, previous) and
         known_request?(request, cut["to"], manifest["generator"]) do
      {cut, Map.put(summaries, cut["request_id"], manifest["sources"])}
    else
      {nil, summaries}
    end
  end

  defp inherited?(%{"previous" => nil}, _), do: true

  defp inherited?(%{"previous" => id, "sources" => sources}, %{"request_id" => id} = prior),
    do: prior["provenance"]["sources"] -- sources == []

  defp inherited?(_, _), do: false

  defp known_request?(%{"model" => model, "entry_ids" => ids} = request, last, model)
       when is_list(ids),
       do: List.last(ids) == last <> "-summarise" and RequestSnapshot.verify(request) == :ok

  defp known_request?(_, _, _), do: false

  defp valid_manifest?(
         %{
           "version" => @version,
           "grant_sha256" => grant,
           "sources" => sources,
           "generator" => model,
           "previous" => previous
         },
         %{grant: grant} = view
       )
       when is_list(sources) and length(sources) <= @max_sources and is_binary(model) and
              (is_binary(previous) or is_nil(previous)) do
    Enum.all?(sources, fn
      %{"entry_id" => id} = ref -> ref in List.wrap(view.refs[id])
      _ -> false
    end)
  end

  defp valid_manifest?(_, _), do: false

  @spec prepare(view :: t(), elder :: [Entry.t()]) :: {:ok, [Entry.t()], map()} | :stale
  def prepare(%{grant: nil}, _elder), do: :stale

  def prepare(view, elder) do
    checked = filter(view, elder)
    inherited = get_in(view, [:previous, "provenance", "sources"]) || []

    sources =
      checked
      |> Enum.flat_map(&dependencies(view, &1))
      |> Enum.concat(inherited)
      |> Enum.uniq()
      |> Enum.sort()

    if length(sources) > @max_sources do
      :stale
    else
      {:ok, checked,
       %{
         "version" => @version,
         "grant_sha256" => view.grant,
         "generator" => view.model,
         "previous" => get_in(view, [:previous, "request_id"]),
         "sources" => sources
       }}
    end
  end

  @spec filter(view :: t(), entries :: [Entry.t()]) :: [Entry.t()]
  def filter(view, entries), do: Enum.map(entries, &project(view, &1))

  # Snapshots and documents are audit records, not model messages. Keep
  # request IDs and final digests for retry verification, without forwarding
  # old system prompts or the private contents of previous checkpoints.
  defp project(_, %{type: :request} = e),
    do: %{e | payload: Map.take(e.payload, ~w(id kind audited_entry_sha256))}

  defp project(_, %{type: type} = e) when type in [:extension_state, :compaction],
    do: %{e | payload: %{}}

  defp project(view, %{type: type} = entry) when type in [:user, :tool_result, :assistant] do
    if withheld?(view, entry), do: Redaction.replace(entry), else: entry
  end

  defp project(_, entry), do: entry

  defp withheld?(%{grant: nil, prompt: id}, entry), do: entry.id != id

  defp withheld?(view, entry), do: view.refs[entry.id] == :withheld

  # A model can quote a tool result even when the original user message
  # already fell outside the tail. Attach those dependencies to the result
  # before walking the requests that consumed it.
  defp link_results(recent, view) do
    for %{type: :tool_result, id: id, payload: payload} <- recent,
        payload["name"] == "agent_memory" or
          get_in(payload, ["metadata", "evidence_origin"]) == "derived",
        reduce: view.refs do
      refs -> Map.put_new(refs, id, result_refs(view, payload))
    end
  end

  defp result_refs(_, %{"name" => "agent_memory", "structured_content" => %{"action" => action}})
       when action in ["record", "forget", "list"], do: []

  defp result_refs(view, payload) do
    rows = citations(payload)

    if rows != [] and Enum.all?(rows, &current?(view, &1)),
      do: Enum.flat_map(rows, &view.refs[&1["entry_id"]]),
      else: :withheld
  end

  defp current?(view, %{"entry_id" => id, "key" => key, "revision" => revision}) do
    Enum.any?(List.wrap(view.refs[id]), &match?(%{"key" => ^key, "revision" => ^revision}, &1))
  end

  defp current?(_, _), do: false

  defp citations(%{"structured_content" => %{"historical_evidence" => row}}), do: [row]
  defp citations(%{"structured_content" => %{"matches" => rows}}) when is_list(rows), do: rows
  defp citations(_), do: []

  defp dependencies(view, entry) do
    for ref when is_map(ref) <- List.wrap(view.refs[entry.id]), do: ref
  end
end
