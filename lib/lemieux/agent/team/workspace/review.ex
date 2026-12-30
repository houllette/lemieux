defmodule Lemieux.Agent.Team.Workspace.Review do
  @moduledoc false

  alias Lemieux.Entry
  alias Lemieux.Environment
  alias Lemieux.Session
  alias Lemieux.Tool.FileState
  alias Lemieux.Transcript
  alias Lemieux.Writers
  alias Lemieux.Writers.Artifact
  alias Lemieux.Writers.Scoped
  alias Lemieux.Writers.Worktree

  # The report and patch are one byte stream. A large final answer can
  # occupy several pages before the first byte of the patch is shown.
  @page_bytes 8_000

  @doc "Freezes an idle member's complete answer and patch. Subsequent pages read the same files."
  @spec page(
          adapter :: tuple(),
          member :: map(),
          offset :: non_neg_integer(),
          max_bytes :: pos_integer()
        ) ::
          {:ok, map(), map()} | {:error, term()}
  def page(adapter, member, offset, max_bytes) when is_integer(max_bytes) and max_bytes > 0 do
    with {:ok, review} <- begin_page(adapter, member, offset),
         artifact = review.artifact,
         :ok <- Scoped.visible(member.source, artifact.paths),
         {:ok, patch, report} <- Artifact.read_verified(artifact),
         {:ok, %{"report" => %{"summary" => summary}}} <- JSON.decode(report),
         true <- String.valid?(patch) do
      fit(review, summary, patch, offset, max_bytes, min(max_bytes, @page_bytes))
    else
      false -> {:error, :invalid_patch_or_report}
      {:error, _reason} = error -> error
    end
  end

  def page(_adapter, _member, _offset, _max_bytes), do: {:error, :review_page_too_large}

  # A host's limit includes JSON escaping, scope metadata and, on the final
  # page, the digest itself. A rejected response cannot count as a review.
  defp fit(_review, _summary, _patch, _offset, _max_bytes, 0),
    do: {:error, :review_page_too_large}

  defp fit(review, summary, patch, offset, max_bytes, limit) do
    artifact = review.artifact
    {summary_part, patch_part, next} = parts(summary, patch, offset, limit)
    size = byte_size(summary) + byte_size(patch)

    page = %{
      "member" => artifact.writer_id,
      "paths" => artifact.paths,
      "summary" => summary_part,
      "patch" => patch_part,
      "checks" => artifact.verification,
      "offset" => offset,
      "bytes" => size,
      "next_offset" => if(next < size, do: next)
    }

    page = if next == size, do: Map.put(page, "digest", artifact.digest), else: page

    if next > offset and byte_size(JSON.encode!(page)) <= max_bytes do
      {:ok, page, Map.merge(review, %{through: next, complete?: next == size})}
    else
      fit(review, summary, patch, offset, max_bytes, div(next - offset, 2))
    end
  end

  defp begin_page(adapter, member, 0), do: capture(adapter, member)

  defp begin_page(_adapter, %{review: %{through: offset, complete?: false} = review}, offset),
    do: {:ok, review}

  defp begin_page(_adapter, _member, _offset), do: {:error, :review_pages_must_be_contiguous}

  defp parts(summary, patch, start, limit) do
    summary_offset = min(start, byte_size(summary))
    patch_offset = max(start - byte_size(summary), 0)
    summary_part = part(summary, summary_offset, limit)

    patch_part =
      if byte_size(summary_part) + summary_offset == byte_size(summary),
        do: part(patch, patch_offset, limit - byte_size(summary_part)),
        else: ""

    {summary_part, patch_part, start + byte_size(summary_part) + byte_size(patch_part)}
  end

  defp part(bytes, offset, limit) do
    value = binary_part(bytes, offset, min(limit, byte_size(bytes) - offset))
    if String.valid?(value), do: value, else: part(bytes, offset, limit - 1)
  end

  defp capture({Worktree, state}, member) do
    with {:ok, snapshot} <- snapshot(member),
         :ok <- file_effects(snapshot, member.tools),
         {:ok, report} <- report(snapshot.entries),
         result = %{session_id: snapshot.id, entries: snapshot.entries, report: report},
         {:ok, artifact} <-
           Worktree.export_checked(
             state,
             member.workspace,
             member.plan,
             result,
             &verify(member, snapshot, &1)
           ) do
      {:ok, %{artifact: artifact, revision: Transcript.revision(snapshot.entries)}}
    end
  end

  # A member can lose a race to claim a task. Its peer capability cannot
  # mutate files, and the transcript still records every communication.
  defp file_effects(%{entries: entries, id: id}, tools) do
    entries =
      if Enum.any?(tools, &is_struct(&1, Lemieux.Extensions.Team.Tool)),
        do: Enum.reject(entries, &non_file_call?(&1, id)),
        else: entries

    Writers.check_effects(entries, tools)
  end

  defp non_file_call?(%{type: :tool_result, payload: %{"name" => "team"}}, _id), do: true

  # Loading applicable rules denies one call before execution. Only the
  # exact invocation that recorded a successful rule activation can be
  # excluded. Permission denials, crashes and unconfirmed writes still fail.
  defp non_file_call?(
         %{type: :tool_result, payload: %{"name" => name, "outcome" => "denied"} = payload},
         id
       )
       when name in ["write", "edit"] do
    match?(
      %{"workspace_rules" => "activated", "session_id" => ^id, "revision" => revision}
      when is_integer(revision) and revision > 0,
      payload["receipt"]["reported"]
    )
  end

  defp non_file_call?(_entry, _id), do: false

  defp snapshot(member) do
    case Session.snapshot(member.session) do
      %{status: :idle, pending: [], queued_steers: [], queued_follow_ups: []} = snapshot ->
        {:ok, snapshot}

      _busy ->
        {:error, :writer_busy}
    end
  catch
    :exit, _reason -> {:error, :writer_unavailable}
  end

  # An idle process could have just been started, cancelled or stopped
  # mid-answer. Require successful terminal evidence for every assignment.
  defp report(entries) do
    runs = for %{type: :run_evidence} = entry <- entries, do: entry.payload
    last = entries |> Enum.reverse() |> Enum.find(&(&1.type == :assistant))

    with true <-
           runs != [] and
             Enum.all?(runs, &(&1["stop_reason"] == "stop" and &1["degraded"] != true)),
         %{payload: %{"content" => content} = payload} when is_list(content) <- last,
         true <- payload["partial"] != true,
         summary when summary != "" <- Entry.content_text(content) do
      {:ok, %{"summary" => summary, "critical_findings" => [], "uncertainties" => []}}
    else
      _unfinished -> {:error, :unfinished_writer}
    end
  end

  defp verify(member, snapshot, paths) do
    cwd = member.workspace.cwd

    context = %{
      supervisor: snapshot.supervisor,
      session: member.session,
      session_id: snapshot.id,
      cwd: cwd
    }

    recorded =
      for %{
            type: :tool_result,
            payload: %{"error" => false, "name" => name, "arguments" => %{"path" => path}}
          } <- snapshot.entries,
          name in ["write", "edit"],
          is_binary(path),
          into: MapSet.new(),
          do: Path.relative_to(Path.expand(path, cwd), cwd)

    with :ok <- Scoped.visible(member.source, paths) do
      if Enum.all?(paths, &MapSet.member?(recorded, &1)),
        do: check_files(cwd, paths, context),
        else: {:error, :unrecorded_writer_change}
    end
  end

  @doc "Repeats structural checks on the candidate and primary trees before optional host checks."
  @spec checks(cwd :: Path.t(), paths :: [Path.t()], extra :: function() | nil) ::
          {:ok, map()} | {:error, term()}
  def checks(cwd, paths, extra) do
    with {:ok, structural} <- check_files(cwd, paths, nil) do
      if is_function(extra, 1), do: extra.(cwd), else: {:ok, structural}
    end
  end

  defp check_files(cwd, paths, context) do
    case Enum.find_value(paths, &invalid_file(cwd, &1, context)) do
      nil -> {:ok, %{"status" => "passed", "check" => "UTF-8 text and Elixir/JSON syntax"}}
      reason -> {:error, reason}
    end
  end

  defp invalid_file(cwd, path, context) do
    with {:ok, bytes} <- Environment.read_file(Environment.local(), cwd, path),
         true <- String.valid?(bytes) and not String.contains?(bytes, <<0>>) do
      # Even a path the writer successfully touched can have changed independently.
      if is_nil(context) or FileState.seen(context, path) == {:ok, FileState.fingerprint(bytes)},
        do: syntax(Path.extname(path), path, bytes),
        else: :unrecorded_writer_change
    else
      _invalid -> {:invalid_text, path}
    end
  end

  # Parsing must never compile, evaluate or intern identifiers supplied by a writer.
  defp syntax(ext, path, bytes) when ext in [".ex", ".exs"] do
    case Code.string_to_quoted(bytes,
           emit_warnings: false,
           static_atoms_encoder: fn name, _metadata -> {:ok, name} end
         ) do
      {:ok, _ast} ->
        nil

      {:error, {location, _error, _token}} ->
        {:invalid_elixir, path, Keyword.get(location, :line, 1)}
    end
  end

  defp syntax(".json", path, bytes) do
    case JSON.decode(bytes) do
      {:ok, _data} -> nil
      {:error, _reason} -> {:invalid_json, path}
    end
  end

  defp syntax(_extension, _path, _bytes), do: nil

  @doc "Rechecks the exact reviewed transcript, patch and report at integration."
  @spec accepted(adapter :: tuple(), member :: map(), digest :: String.t()) ::
          {:ok, Artifact.t()} | {:error, term()}
  def accepted(_adapter, %{violation?: true}, _digest), do: {:error, :scope_violation}

  def accepted(
        adapter,
        %{review: %{complete?: true, artifact: %{digest: digest} = artifact}} = member,
        digest
      ) do
    with :ok <- Artifact.verify(artifact),
         {:ok, current} <- capture(adapter, member) do
      if current.artifact.digest == digest, do: {:ok, artifact}, else: {:error, :stale_review}
    end
  end

  def accepted(_adapter, _member, _digest), do: {:error, :complete_review_required}

  @doc "Check the live member again after staging and before applying."
  @spec current?(member :: map()) :: boolean()
  def current?(member) do
    case snapshot(member) do
      {:ok, snapshot} ->
        Transcript.revision(snapshot.entries) == member.review.revision and
          Scoped.visible(member.source, member.review.artifact.paths) == :ok

      _error ->
        false
    end
  end
end
