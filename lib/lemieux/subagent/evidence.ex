defmodule Lemieux.Subagent.Evidence do
  @moduledoc """
  Connects a finding to numbered text the scout received.

  An observation proves only that the cited range appeared in a successful
  read. A fresh digest identifies the same file at group settlement. Neither
  decides whether the lines imply the claim. That decision belongs to a
  reviewer or a host check in `Lemieux.Subagent.Acceptance`.

  A source check only opens previously observed files through the same local
  file environment. Unread paths, edited tool output, custom environments,
  large reads and timeouts never gain an assertion of freshness.
  """

  alias Lemieux.Environment
  alias Lemieux.Session.Boot
  alias Lemieux.Subagent.Acceptance
  alias Lemieux.Subagent.Result
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Tool.FileState
  alias Lemieux.Tools.Read

  @max_reads 64
  @max_claims 64
  @max_refs 8
  @max_checks 16
  @max_bytes 8 * 1024 * 1024
  @max_wait 250

  @doc false
  @spec attach(
          result :: Result.t(),
          request :: Lemieux.Subagent.Request.t(),
          entries :: list(),
          context :: map(),
          opts :: map()
        ) :: Result.t()
  def attach(result, request, entries, context, opts) do
    read? = Enum.any?(request.definition.tools, &(&1 == Read or match?(%Read.OneFile{}, &1)))
    reads = if read?, do: reads(entries, context.cwd), else: []

    claims =
      result.findings
      |> Enum.take(@max_claims)
      |> Enum.with_index(1)
      |> Enum.map(fn {finding, index} -> claim(finding, index, reads, context.cwd) end)

    evidence = %{
      "status" => status(claims, length(result.findings)),
      "claims" => claims,
      "reads" => reads
    }

    result = %{result | evidence: evidence}
    assess(result, request.task, context.supervisor, opts)
  end

  defp assess(result, %{acceptance_criteria: []}, _supervisor, _opts), do: result

  defp assess(result, task, supervisor, opts) do
    fallback = Acceptance.assess(result, task, %{})
    checks = opts.acceptance_checks

    if is_map(checks) and map_size(checks) > 0 and result.status == :ok do
      bounded(supervisor, opts.remaining, fallback, fn ->
        Acceptance.assess(result, task, checks)
      end)
    else
      fallback
    end
  end

  # Keep the newest windows. All the original receipts remain in the child
  # transcript even when the summary reaches its limit.
  defp reads(entries, cwd) do
    entries
    |> Enum.reverse()
    |> Stream.flat_map(&window(&1, cwd))
    |> Enum.take(@max_reads)
  end

  defp window(
         %{
           type: :tool_result,
           id: id,
           payload:
             %{
               "name" => "read",
               "arguments" => %{"path" => path},
               "error" => false,
               "metadata" => %{"read_window" => window},
               "output" => text
             } = payload
         },
         cwd
       )
       when is_binary(path) and is_binary(text) and is_map(window) do
    if payload["hook_rewritten"] != true and
         FileState.fingerprint(text) == window["output_sha256"] do
      [
        window
        |> Map.drop(["output_sha256"])
        |> Map.merge(%{
          "path" => relative(path, cwd),
          "read_path" => path,
          "entry_id" => id
        })
      ]
    else
      []
    end
  end

  defp window(_entry, _cwd), do: []

  defp relative(path, cwd), do: path |> Path.expand(cwd) |> Path.relative_to(cwd)

  defp claim(%{"evidence" => refs}, index, reads, cwd) when is_list(refs) do
    sources = refs |> Enum.take(@max_refs) |> Enum.map(&source(&1, reads, cwd))

    label =
      cond do
        refs == [] -> "uncited"
        length(refs) > @max_refs -> "incomplete"
        Enum.all?(sources, &(&1["status"] == "observed")) -> "observed"
        true -> "unsupported"
      end

    %{"finding" => index, "status" => label, "sources" => sources}
  end

  defp claim(_finding, index, _reads, _cwd),
    do: %{"finding" => index, "status" => "uncited", "sources" => []}

  defp status([], _count), do: "uncited"
  defp status(_claims, count) when count > @max_claims, do: "incomplete"

  defp status(claims, _count) do
    if Enum.all?(claims, &(&1["status"] == "observed")), do: "observed", else: "unsupported"
  end

  defp source(%{"ref" => path, "locator" => locator} = ref, reads, cwd)
       when is_binary(path) and is_binary(locator) do
    path = relative(path, cwd)

    with {:ok, first, last} <- range(locator),
         {:ok, window} <- match_read(reads, path, first, last, ref["digest"]) do
      %{
        "status" => "observed",
        "entry_id" => window["entry_id"],
        "path" => path,
        "first" => first,
        "last" => last
      }
    else
      {:error, reason} -> %{"status" => reason}
    end
  end

  defp source(_ref, _reads, _cwd), do: %{"status" => "invalid_locator"}

  defp range(locator) do
    case Regex.run(
           ~r/\A[Ll]?([1-9][0-9]{0,8})(?:-[Ll]?([1-9][0-9]{0,8}))?\z/,
           String.trim(locator)
         ) do
      [_, line] ->
        {:ok, String.to_integer(line), String.to_integer(line)}

      [_, from, to] ->
        first = String.to_integer(from)
        last = String.to_integer(to)
        if first <= last, do: {:ok, first, last}, else: {:error, "invalid_locator"}

      _invalid ->
        {:error, "invalid_locator"}
    end
  end

  defp match_read(reads, path, first, last, digest) do
    file = Enum.filter(reads, &(&1["path"] == path))
    covering = Enum.filter(file, &(&1["first"] <= first and &1["last"] >= last))

    complete =
      Enum.reject(covering, fn window ->
        Enum.any?(window["partial_lines"], &(&1 in first..last))
      end)

    match = Enum.find(complete, &(is_nil(digest) or digest == &1["sha256"]))

    cond do
      file == [] -> {:error, "unread"}
      covering == [] -> {:error, "out_of_range"}
      complete == [] -> {:error, "partial_line"}
      is_nil(match) -> {:error, "digest_mismatch"}
      true -> {:ok, match}
    end
  end

  @doc false
  @spec review(results :: [Result.t()], context :: map(), opts :: map()) :: map()
  def review(results, context, opts) do
    reads =
      for result <- results,
          read <- result.evidence["reads"] || [],
          do: Map.put(read, "child", result.child_id)

    citations =
      for result <- results,
          claim <- result.evidence["claims"] || [],
          source <- claim["sources"],
          source["status"] == "observed" do
        finding = Enum.at(result.findings, claim["finding"] - 1)
        Map.merge(source, %{"child" => result.child_id, "claim" => finding["claim"]})
      end

    ids = MapSet.new(citations, & &1["entry_id"])
    cited = Enum.filter(reads, &MapSet.member?(ids, &1["entry_id"]))

    %{
      "sources" => freshness(cited, context, opts),
      "overlap" => intersections(reads, :read),
      # Different claims about the same lines warrant comparison. They can
      # be complementary, so the runtime stops short of declaring a conflict.
      "compare" => intersections(citations, :claim)
    }
  end

  defp intersections(rows, kind) do
    rows
    |> Enum.take(@max_reads * 4)
    |> pairs()
    |> Stream.flat_map(fn {a, b} -> intersection(a, b, kind) end)
    |> Stream.uniq()
    |> Enum.take(32)
  end

  defp pairs(rows) do
    Stream.unfold(rows, fn
      [] -> nil
      [head | rest] -> {Stream.map(rest, &{head, &1}), rest}
    end)
    |> Stream.concat()
  end

  defp intersection(a, b, kind) do
    first = max(a["first"], b["first"])
    last = min(a["last"], b["last"])

    if a["child"] != b["child"] and a["path"] == b["path"] and first <= last and
         (kind == :read or a["claim"] != b["claim"]) do
      [
        %{
          "path" => a["path"],
          "first" => first,
          "last" => last,
          "children" => [a["child"], b["child"]]
        }
      ]
    else
      []
    end
  end

  defp freshness([], _context, _opts), do: []

  defp freshness(reads, context, opts) do
    %{supervisor: supervisor, cwd: cwd, environment: env} = context

    current =
      if opts.check_sources and match?({:ok, _}, Environment.local_files(env)) do
        bounded(supervisor, opts.remaining, %{}, fn -> fingerprints(reads, env, cwd) end)
      else
        %{}
      end

    Enum.map(reads, fn read ->
      digest = current[read["read_path"]]

      status =
        cond do
          is_nil(digest) or is_nil(read["sha256"]) -> "unverified"
          digest == read["sha256"] -> "current"
          true -> "stale"
        end

      %{"entry_id" => read["entry_id"], "status" => status}
    end)
  end

  # Reopen only actual tool paths. Never follow a model-supplied citation.
  # Read at most the observed size plus one chunk across each selected file.
  defp fingerprints(reads, env, cwd) do
    reads
    |> Enum.filter(&is_binary(&1["sha256"]))
    |> Enum.uniq_by(& &1["read_path"])
    |> Enum.take(@max_checks)
    |> Enum.reduce({%{}, @max_bytes}, fn read, {digests, remaining} ->
      path = read["read_path"]
      size = read["bytes"]

      if size <= remaining,
        do: {Map.put(digests, path, digest(env, cwd, path, size)), remaining - size},
        else: {digests, remaining}
    end)
    |> elem(0)
  end

  defp digest(env, cwd, path, size) do
    case Environment.stream_file(env, cwd, path) do
      {:ok, chunks} ->
        chunks
        |> Enum.reduce_while({:crypto.hash_init(:sha256), 0}, &hash_chunk(&1, &2, size))
        |> finish_hash()

      {:error, :enoent} ->
        :changed

      {:error, _reason} ->
        nil
    end
  rescue
    _error in File.Error -> nil
  end

  defp hash_chunk(chunk, {_hash, bytes}, size) when bytes + byte_size(chunk) > size,
    do: {:halt, :changed}

  defp hash_chunk(chunk, {hash, bytes}, _size),
    do: {:cont, {:crypto.hash_update(hash, chunk), bytes + byte_size(chunk)}}

  defp finish_hash(:changed), do: :changed
  defp finish_hash({hash, _}), do: hash |> :crypto.hash_final() |> Base.encode16(case: :lower)

  defp bounded(_supervisor, remaining, fallback, _fun) when remaining <= 0, do: fallback

  defp bounded(supervisor, remaining, fallback, fun) do
    group = self()

    task =
      Task.Supervisor.async_nolink(Sup.task_supervisor(supervisor), fn ->
        Boot.own_lifetime(group)
        fun.()
      end)

    case Task.yield(task, min(@max_wait, remaining)) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _failed -> fallback
    end
  end
end
