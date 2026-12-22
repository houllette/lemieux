defmodule Lemieux.Extensions.Continuity.Redaction do
  @moduledoc false

  alias Lemieux.{Entry, Request, RequestSnapshot}

  @withheld "[Historical evidence withheld]"

  # Preserve the IDs used for compaction boundaries and tool pairing. In
  # particular, model-selected writes can repeat a quote in their arguments.
  @doc "Substitutes a marked placeholder for the withheld entry payload."
  @spec replace(entry :: Entry.t()) :: Entry.t()
  def replace(entry) do
    %{entry | payload: placeholder(entry), meta: Map.put(entry.meta, "continuity_withheld", true)}
  end

  defp placeholder(%{type: :user}), do: %{"text" => @withheld}

  defp placeholder(%{type: :tool_result, payload: payload}) do
    payload |> Map.take(~w(name call_id error)) |> Map.put("output", @withheld)
  end

  defp placeholder(%{type: :assistant, payload: payload}) do
    calls = for call <- payload["tool_calls"] || [], do: Map.put(call, "arguments", %{})
    %{"content" => [%{"type" => "text", "text" => @withheld}], "tool_calls" => calls}
  end

  # Entry IDs survive replacement. A later answer is independent only if the
  # final snapshot proves the model saw the placeholder for that ID.
  @doc "Records the identities of withheld entries for the request audit."
  @spec audit(request :: Request.t()) :: Request.t()
  def audit(request) do
    ids = for entry <- request.entries, entry.meta["continuity_withheld"], do: entry.id

    if ids == [] do
      request
    else
      context = Map.update(request.context, :audit_entry_ids, ids, &Enum.uniq(ids ++ &1))
      %{request | context: context}
    end
  end

  @doc "Verifies that the snapshot contains the digest of the replacement entry."
  @spec confirmed?(entry :: Entry.t() | nil, snapshot :: map()) :: boolean()
  def confirmed?(%{id: id, type: type} = entry, snapshot)
      when type in [:user, :assistant, :tool_result] do
    digest = get_in(snapshot, ["audited_entry_sha256", id])
    is_binary(digest) and digest == RequestSnapshot.entry_digest(replace(entry))
  end

  def confirmed?(_, _), do: false
end
