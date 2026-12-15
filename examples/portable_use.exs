defmodule PortableUse do
  @moduledoc """
  Owner-side observation for the portable procedure example. Keep this check
  outside the extension. It cannot choose its grader or certify its own use.
  A correct output also occurs without a policy read, so match both complete
  tool results to the final request that actually led to the write.

  This small static procedure fits on one page. Reject partial output and
  ambiguous writes. The caller separately checks the file on disk, the
  approval, the archive and restoration of the previous host configuration.
  """
  alias Lemieux.Contract
  alias Lemieux.Entry
  alias Lemieux.Harness.Snapshot
  alias Lemieux.RequestSnapshot

  @root Path.join(__DIR__, "extensions/portable_procedure/procedure")
  @policy "references/rules.json"
  @name "preserve-records"

  @spec observe!(transcript :: [map()], expected :: map(), records :: [String.t()]) :: map()
  def observe!(transcript, %{"id" => id, "sha256" => digest}, records) do
    entries = Enum.map(transcript, &Entry.from_json!/1)
    [%{type: :session, payload: %{"cwd" => cwd, "model" => model}} | _] = entries
    [write] = results(entries, "write")
    %{"path" => path, "content" => content} = write.payload["arguments"]
    true = Path.expand(path, cwd) == Path.join(cwd, "normalized.json")
    ^records = JSON.decode!(content)
    request = origin!(entries, write)
    snapshot = bound!(entries, request, model, id, digest)
    files = results(entries, "skill")
    [body, policy] = Enum.filter(files, &(&1.payload["arguments"]["name"] == @name))
    true = body.seq < policy.seq and policy.seq < request.seq
    :ok = complete!(body, policy)

    for read <- [body, policy] do
      bound!(entries, origin!(entries, read), model, id, digest)
      true = read.id in request.payload["entry_ids"]
      hash = RequestSnapshot.entry_digest(read)
      ^hash = request.payload["audited_entry_sha256"][read.id]
    end

    report = %{
      "asset_sha256" => digest,
      "model" => model,
      "snapshot_sha256" => snapshot["manifest_sha256"],
      "request_sha256" => request.payload["sha256"],
      "delivered_files" => ["SKILL.md", @policy],
      "tool_output_bytes" => body.payload["output_bytes"] + policy.payload["output_bytes"],
      "action" => "write",
      "result_sha256" => RequestSnapshot.entry_digest(write),
      "outcome_sha256" => Contract.sha256(JSON.encode!(records))
    }

    Map.put(report, "sha256", Contract.digest(report))
  end

  defp results(entries, name) do
    for %{
          type: :tool_result,
          payload: %{
            "name" => ^name,
            "error" => false,
            "outcome" => "success",
            "hook_rewritten" => false
          }
        } = result <- entries,
        do: result
  end

  defp origin!(entries, result) do
    [request_id] =
      for %{type: :assistant, payload: payload, seq: number} <- entries,
          number < result.seq,
          call <- payload["tool_calls"] || [],
          call["id"] == result.payload["call_id"],
          call["name"] == result.payload["name"],
          call["arguments"] == result.payload["arguments"],
          do: payload["request_id"]

    [request] =
      for %{type: :request, payload: %{"id" => ^request_id}} = request <- entries, do: request

    :ok = RequestSnapshot.verify(request.payload)
    true = request.seq < result.seq
    request
  end

  defp bound!(entries, request, model, id, digest) do
    %{"model" => ^model, "harness_snapshot_id" => key, "harness_snapshot_sha256" => hash} =
      request.payload

    [snapshot] =
      for %{type: :harness_snapshot, payload: %{"id" => ^key} = snapshot, seq: n} <- entries,
          n < request.seq,
          do: snapshot

    :ok = Snapshot.verify(snapshot)

    %{
      "model" => ^model,
      "semantic_sha256" => ^hash,
      "resolved_assets" => [%{"kind" => "skill", "id" => ^id, "sha256" => ^digest}]
    } = snapshot

    snapshot
  end

  defp complete!(body, policy) do
    for result <- [body, policy] do
      true = result.payload["output_bytes"] == byte_size(result.payload["output"])
      true = Map.get(result.payload["arguments"], "part", 1) == 1
    end

    true = body.payload["arguments"]["file"] in [nil, ""]
    @policy = policy.payload["arguments"]["file"]
    # The normal body load renders instructions without YAML frontmatter.
    # Read the expected bytes from the trusted owner copy, never a path the
    # model supplied or a reference it quoted in its answer.
    [_, instructions] =
      File.read!(Path.join(@root, "SKILL.md")) |> String.split("\n---\n", parts: 2)

    true = String.starts_with?(body.payload["output"], "Skill: #{@name}\n")
    true = String.ends_with?(body.payload["output"], "\n\n" <> String.trim(instructions))
    expected = "Skill: #{@name}\nFile: #{@policy}\n\n" <> File.read!(Path.join(@root, @policy))
    ^expected = policy.payload["output"]
    :ok
  end
end
