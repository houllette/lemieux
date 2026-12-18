defmodule Lemieux.Extensions.Continuity.Projection do
  @moduledoc false

  alias Lemieux.{Contract, Entry, RequestSnapshot}
  alias Lemieux.Extensions.Continuity.Dependencies
  alias Lemieux.Extensions.SourceMemory.Capture
  alias Lemieux.RepositoryContext.Worker

  @max_sources 128
  @version 1
  @withheld "[Historical evidence withheld]"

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
      %{view | previous: previous(recent, view)}
    else
      _unavailable -> base
    end
  end

  defp authorized(policy, %{session_id: id, through: through}) do
    %{capture: capture, authorize: authorize, timeout_ms: timeout} = policy

    Worker.run(
      fn ->
        with {:ok, scope, epoch, revision} <- authorize.(id),
             true <-
               valid_id?(scope) and valid_id?(epoch) and (is_nil(revision) or valid_id?(revision)),
             {:ok, refs} <- captured(capture, id, through, scope, revision) do
          grant = Contract.sha256(JSON.encode!([id, scope, epoch, not is_nil(capture)]))
          {:ok, grant, refs}
        end
      end,
      timeout
    )
  end

  defp valid_id?(id), do: is_binary(id) and byte_size(id) in 1..256 and String.valid?(id)

  defp captured(nil, _, _, _, _), do: {:ok, %{}}

  defp captured(worker, id, through, scope, revision),
    do: Capture.references(worker, id, through, scope, revision)

  defp previous(recent, view) do
    with %{type: :compaction, payload: cut} <-
           Enum.find(recent, &(&1.type in [:fork, :compaction])),
         %{"summary" => text, "request_id" => request, "provenance" => provenance}
         when is_binary(text) and is_binary(request) <- cut,
         :ok <- Contract.verify_digest(cut, "provenance_sha256"),
         true <- valid_manifest?(provenance, view),
         true <- known_request?(recent, request, provenance["generator"]) do
      cut
    else
      _ -> nil
    end
  end

  defp known_request?(entries, id, model) do
    Enum.any?(entries, fn
      %{
        type: :request,
        payload: %{"kind" => "compaction", "id" => ^id, "model" => ^model} = request
      } ->
        RequestSnapshot.verify(request) == :ok

      _ ->
        false
    end)
  end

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
    if withheld?(view, entry), do: redact(entry), else: entry
  end

  defp project(_, entry), do: entry

  defp withheld?(%{grant: nil, prompt: id}, entry), do: entry.id != id

  defp withheld?(view, entry) do
    view.refs[entry.id] == :withheld or derived_withheld?(view, entry)
  end

  defp derived_withheld?(view, %{type: :tool_result, payload: payload}) do
    if payload["name"] == "agent_memory" or
         get_in(payload, ["metadata", "evidence_origin"]) == "derived" do
      rows = citations(payload)
      rows == [] or Enum.any?(rows, &(not current?(view, &1)))
    else
      false
    end
  end

  defp derived_withheld?(_, _), do: false

  defp current?(view, %{"entry_id" => id, "key" => key, "revision" => revision}) do
    Enum.any?(List.wrap(view.refs[id]), &match?(%{"key" => ^key, "revision" => ^revision}, &1))
  end

  defp current?(_, _), do: false

  defp citations(%{"structured_content" => %{"historical_evidence" => row}}), do: [row]
  defp citations(%{"structured_content" => %{"matches" => rows}}) when is_list(rows), do: rows
  defp citations(_), do: []

  defp dependencies(view, entry) do
    ids = [entry.id | for(%{"entry_id" => id} <- citations(entry.payload), do: id)]
    for id <- ids, ref when is_map(ref) <- List.wrap(view.refs[id]), do: ref
  end

  defp redact(%{type: :user} = entry), do: %{entry | payload: %{"text" => @withheld}}

  defp redact(%{type: :tool_result} = entry) do
    payload = Map.take(entry.payload, ~w(name call_id error))
    %{entry | payload: Map.put(payload, "output", @withheld)}
  end

  defp redact(%{type: :assistant} = entry) do
    calls = for call <- entry.payload["tool_calls"] || [], do: Map.put(call, "arguments", %{})

    %{
      entry
      | payload: %{"content" => [%{"type" => "text", "text" => @withheld}], "tool_calls" => calls}
    }
  end
end
