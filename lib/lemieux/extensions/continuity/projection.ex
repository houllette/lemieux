defmodule Lemieux.Extensions.Continuity.Projection do
  @moduledoc false

  alias Lemieux.{Contract, Entry, RequestSnapshot}
  alias Lemieux.Extensions.AgentMemory
  alias Lemieux.Extensions.AgentMemory.Tool
  alias Lemieux.Extensions.Continuity.{Delivery, Dependencies, EpisodeHistory, Redaction}
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Extensions.SourceMemory.Capture
  alias Lemieux.RepositoryContext.Worker

  @max_sources 128
  @version 1

  @type t :: %{
          refs: map(),
          grant: String.t() | nil,
          check: String.t() | nil,
          previous: map() | nil,
          model: String.t(),
          prompt: String.t() | nil
        }

  # Compaction callbacks execute in the session. Only host grants and
  # bounded references cross the worker boundary. Reading session memory
  # with Memory.list/1 would call the session that is waiting for us.
  @doc "Builds a view of transcript entries under the current continuity policy."
  @spec new(policy :: map(), entries :: [Entry.t()], context :: map()) :: t()
  def new(policy, entries, context) do
    recent = Enum.reverse(entries)

    base = %{
      refs: %{},
      grant: nil,
      previous: nil,
      check: nil,
      model: context.model,
      prompt: fresh_prompt(recent)
    }

    current = Enum.take_while(recent, &current_history?/1)
    project = project_claims(policy.agent_memory, current)
    claims = EpisodeHistory.claims(policy[:episodes], current)

    with {:ok, {:ok, grant, recall_grant, captured, floor}} <-
           authorized(policy, context, project, claims),
         {:ok, refs} <- Dependencies.collect(recent, context.session_id, captured) do
      refs = EpisodeHistory.prune(refs, recent, floor)
      refs = EpisodeHistory.protect_origins(refs, current)

      refs = withhold(refs, policy)

      recheck = policy[:episodes] || project
      check = if recheck && context[:purpose] == :request, do: recall_grant
      view = %{base | refs: refs, grant: grant, check: check}
      {previous, summaries} = history(entries, view)
      refs = link_results(current, view)
      linked = Dependencies.link_answers(current, refs, summaries, recall_grant)
      %{view | refs: linked, previous: previous}
    else
      _unavailable -> base
    end
  end

  defp withhold(refs, %{withhold: true}), do: Map.new(refs, fn {id, _} -> {id, :withheld} end)
  defp withhold(refs, _), do: refs

  # Expiry or refusal to retain a span must not erase the user's current
  # instruction on its first dispatch. A retry and a summarizer both have
  # to check the original evidence again.
  defp fresh_prompt(recent) do
    case Enum.find(
           recent,
           &(&1.type == :user or (&1.type == :request and &1.payload["kind"] == "turn"))
         ) do
      %{type: :user, id: id} -> id
      _ -> nil
    end
  end

  defp authorized(policy, %{session_id: id, through: through}, project, claims) do
    %{capture: capture, authorize: authorize, timeout_ms: timeout} = policy

    Worker.run(
      fn ->
        # The stock host marks every enrolled original before publication.
        # After revocation, project nothing from that grant. The markers,
        # original requests and citations still protect dependent answers
        # without dropping unrelated messages or fresh session checkpoints.
        episodes =
          unless AgentMemory.withdrawn?(policy.agent_memory && policy.agent_memory.tool),
            do: policy[:episodes]

        with {:ok, scope, epoch, revision} = binding <- authorize.(id),
             true <- SourceMemory.valid_grant?(binding),
             {:ok, refs} <- captured(capture, id, through, scope, revision),
             outer = Contract.sha256(JSON.encode!([id, scope, epoch, not is_nil(capture)])),
             {:ok, grant, floor, history} <- EpisodeHistory.verify(episodes, id, claims, outer) do
          refs = Dependencies.combine(refs, history)

          {:ok, grant, SourceMemory.grant_digest(id, binding),
           Dependencies.project(refs, project), floor}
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

  # Recheck references returned by the configured memory tool or delivered
  # by an explicit project batch bound to a promotion grant. An answer
  # quoting the batch would otherwise be withheld even while it was live.
  # Carry bounded IDs into the validity worker, never the transcript or an
  # excerpt. An older reference outside the bound cannot verify a result.
  defp project_claims(%{tool: %{mode: :project} = tool, keys: keys}, recent) do
    memory = Tool.durable(tool)
    explicit = keys

    claims =
      recent
      |> Stream.flat_map(&project_rows(&1, explicit))
      |> Stream.filter(&valid_claim?/1)
      |> Stream.map(&Map.take(&1, ~w(key entry_id revision session_id)))
      |> Stream.uniq()
      |> Enum.take(8)

    {memory, claims}
  end

  defp project_claims(_, _), do: nil

  defp current_history?(%{type: :fork}), do: false
  defp current_history?(%{type: :compaction, payload: %{"summary" => nil}}), do: false
  defp current_history?(_), do: true

  defp project_rows(
         %{
           type: :extension_state,
           payload: %{
             "namespace" => "continuity.recall",
             "value" => %{"via" => "project", "sources" => sources}
           }
         },
         _
       )
       when is_list(sources), do: sources

  defp project_rows(
         %{
           type: :extension_state,
           payload: %{
             "namespace" => "continuity.recall",
             "value" => %{"reason" => "explicit_keys", "sources" => sources}
           }
         },
         [_ | _] = keys
       )
       when is_list(sources),
       do: for(%{"key" => key} = source <- sources, key in keys, do: source)

  defp project_rows(
         %{
           type: :tool_result,
           payload:
             %{
               "name" => "agent_memory",
               "structured_content" => %{"lifetime" => "project"}
             } = payload
         },
         _
       ),
       do: citations(payload)

  defp project_rows(_, _), do: []

  defp valid_claim?(%{"entry_id" => id, "key" => key} = claim)
       when is_binary(id) and byte_size(id) in 1..256 and is_binary(key) and
              byte_size(key) in 1..256 do
    pin = claim["revision"]
    origin = claim["session_id"]

    (is_nil(origin) or (is_binary(origin) and byte_size(origin) in 1..256)) and
      (is_nil(pin) or (is_binary(pin) and byte_size(pin) == 64))
  end

  defp valid_claim?(_), do: false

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
    Enum.all?(sources, &Dependencies.known?(view.refs, &1))
  end

  defp valid_manifest?(_, _), do: false

  @doc "Prepares older entries and dependency evidence unless the view is stale."
  @spec prepare(view :: t(), elder :: [Entry.t()]) :: {:ok, [Entry.t()], map()} | :stale
  def prepare(%{grant: nil}, _elder), do: :stale

  def prepare(view, elder) do
    checked = filter(%{view | prompt: nil}, elder)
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

  @doc "Filters entries through the view's visibility decisions."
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
    cond do
      withheld?(view, entry) -> Redaction.replace(entry)
      view.prompt == entry.id -> entry
      true -> Delivery.mark(entry, view.refs[entry.id], view[:check])
    end
  end

  defp project(_, entry), do: entry

  defp withheld?(%{prompt: id}, %{type: :user, id: id}), do: false
  defp withheld?(%{grant: nil}, _entry), do: true
  defp withheld?(view, entry), do: view.refs[entry.id] == :withheld

  # A model can quote a tool result even when the original user message
  # already fell outside the tail. Attach those dependencies to the result
  # before walking the requests that consumed it.
  defp link_results(recent, view) do
    for %{type: :tool_result, id: id, payload: payload} <- recent,
        session_evidence?(payload),
        reduce: view.refs do
      refs -> Map.put_new(refs, id, result_refs(view, payload))
    end
  end

  # Knowledge passages are also marked as derived. A document locator
  # belongs to its own disclosure policy and cannot be a session entry ID.
  defp session_evidence?(%{"name" => "agent_memory"}), do: true

  defp session_evidence?(%{"name" => name}) when name in ["episode_search", "episode_fetch"],
    do: true

  defp session_evidence?(%{"metadata" => %{"evidence_origin" => "derived"}} = payload),
    do: Enum.any?(citations(payload), &match?(%{"entry_id" => _}, &1))

  defp session_evidence?(_), do: false

  defp result_refs(_, %{"name" => "agent_memory", "structured_content" => %{"action" => action}})
       when action in ["record", "forget", "list"], do: []

  defp result_refs(view, payload), do: Dependencies.cited(view.refs, citations(payload))

  defp citations(%{"structured_content" => %{"historical_evidence" => row}}), do: [row]
  defp citations(%{"structured_content" => %{"recorded" => row}}), do: [row]
  defp citations(%{"structured_content" => %{"matches" => rows}}) when is_list(rows), do: rows
  defp citations(_), do: []

  defp dependencies(view, entry) do
    for ref when is_map(ref) <- List.wrap(view.refs[entry.id]), do: ref
  end
end
