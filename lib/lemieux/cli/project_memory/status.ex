defmodule Lemieux.CLI.ProjectMemory.Status do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.{Capture, Corroboration, Encoder, Index, Snapshot, Vectors}
  alias Lemieux.Embeddings

  # The file can be valid for a different model, consent epoch or set
  # of revisions. Count reusable rows separately from whether the whole
  # generation may serve a search. Never build an index to answer status.
  @doc "Reports enrollment and the state of the memory search backend."
  @spec report(encoder :: Encoder.t() | Embeddings.t() | nil, enrolled? :: boolean()) :: map()
  def report(%Encoder{} = encoder, true) do
    case Index.bounded(fn -> inspect_index(encoder) end, 2_000) do
      {:ok, state} -> state
      {:error, :disabled} -> disabled("session_disabled")
      {:error, :timeout} -> unavailable(encoder, nil, "timeout")
      _ -> unavailable(encoder, nil, "snapshot_unavailable")
    end
  end

  def report(%Embeddings{id: id}, _) do
    %{
      "mode" => "one-shot",
      "model" => safe_name(id),
      "effective" => "search",
      "state" => "unindexed",
      "automatic" => "words",
      "indexed" => 0,
      "eligible" => 0,
      "pending" => 0
    }
  end

  def report(_, true), do: disabled("off")
  def report(_, false), do: disabled("not_enrolled")

  defp disabled(reason) do
    %{
      "mode" => "off",
      "effective" => "words",
      "automatic" => "words",
      "state" => "disabled",
      "fallback" => reason,
      "eligible" => 0,
      "indexed" => 0,
      "pending" => 0
    }
  end

  defp inspect_index(encoder) do
    with {:ok, snapshot} <- Snapshot.open(encoder) do
      directory = encoder.policy.directory
      count = map_size(snapshot.docs)

      result =
        case Encoder.identity(encoder) do
          {:ok, space, digest} ->
            loaded = Vectors.read(directory)
            {state, indexed, reason} = classify(loaded, space, snapshot)

            describe(encoder, state, count, indexed, reason, Index.building?(directory))
            |> Map.put("model_digest", digest)
            |> semantic_status(encoder, digest)

          _ ->
            unavailable(encoder, count, "model_unavailable")
        end

      with :ok <- Snapshot.check(snapshot), do: {:ok, result}
    end
  end

  defp semantic_status(%{"state" => "ready"} = status, encoder, digest) do
    if Corroboration.enabled?(encoder, digest),
      do: Map.put(status, "semantic", "corroborated"),
      else: status
  end

  defp semantic_status(status, _, _), do: status

  defp classify(:invalid, _, _), do: {"invalid", 0, "invalid_index"}
  defp classify(:missing, _, %{docs: docs}) when map_size(docs) == 0, do: {"empty", 0, nil}
  defp classify(:missing, _, _), do: {"missing", 0, "missing_index"}

  defp classify({:ok, %{space: space} = index}, space, snapshot) do
    if Index.complete?(snapshot, index) do
      {"ready", map_size(index.rows), nil}
    else
      reused = Enum.count(Map.keys(snapshot.docs), &Map.has_key?(index.rows, &1))
      {"stale", reused, "sources_changed"}
    end
  end

  defp classify({:ok, _}, _, _), do: {"stale", 0, "model_changed"}

  defp unavailable(encoder, count, reason),
    do: describe(encoder, "unavailable", count, 0, reason, false)

  defp describe(encoder, state, count, indexed, reason, building?) do
    %{
      "mode" => encoder.mode,
      "provider" => "ollama",
      "model" => safe_name(encoder.model),
      "effective" => if(state == "ready", do: "search", else: "words"),
      "automatic" => if(encoder.mode == "auto", do: "supported", else: "words"),
      "semantic" => if(encoder.mode == "auto", do: "review_only", else: "off"),
      "state" => if(building?, do: "indexing", else: state),
      "eligible" => count,
      "indexed" => indexed,
      "pending" => count && count - indexed,
      "fallback" => reason
    }
  end

  # Never render arbitrary callback IDs or service failures as diagnostics.
  defp safe_name(id) do
    if is_binary(id) and String.valid?(id) and not Capture.sensitive?(id) and
         Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,155}\z/, id),
       do: id,
       else: "local"
  end

  @doc "Formats the memory search status for terminal display."
  @spec render(status :: map()) :: String.t()
  def render(status) do
    digest = if status["model_digest"], do: String.slice(status["model_digest"], 0, 12)

    choice =
      [status["mode"], status["model"], digest] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")

    progress =
      if status["eligible"],
        do:
          " · #{status["indexed"]} of #{status["eligible"]} indexed · #{status["pending"]} pending"

    automatic =
      case status["semantic"] do
        "corroborated" ->
          "supported quotes · verified paraphrases · other matches for local review"

        "review_only" ->
          "supported quotes · semantic matches for local review"

        _ ->
          "words"
      end

    [
      "Search · #{choice} · explicit #{status["effective"]}",
      "Automatic · #{automatic}",
      "Index · #{status["state"]}#{progress}",
      guidance(status)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp guidance(%{"state" => "indexing"}), do: "Indexing in progress. Check status again."

  defp guidance(%{"fallback" => "not_enrolled"}),
    do: "Enable project memory before configuring search."

  defp guidance(%{"fallback" => "session_disabled"}),
    do: "Check permissions and start a new session."

  defp guidance(%{"fallback" => "model_unavailable"}),
    do: "Check Ollama and the installed local model."

  defp guidance(%{"state" => "unavailable"}), do: "Check project access and retry status."
  defp guidance(%{"fallback" => "model_changed"}), do: "Model changed. Run reindex."

  defp guidance(%{"state" => state}) when state in ["missing", "invalid", "stale"],
    do: "Run reindex to rebuild from current decisions."

  defp guidance(_), do: nil
end
