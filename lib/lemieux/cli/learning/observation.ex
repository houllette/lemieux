defmodule Lemieux.CLI.Learning.Observation do
  @moduledoc false
  alias Lemieux.CLI.Learning.TaskLocal
  alias Lemieux.Contract
  alias Lemieux.Extensions.Capture
  alias Lemieux.Learning.Experience.Lessons
  alias Lemieux.Learning.Refinement

  # Ordinary tasks have no capability to read the host's private evidence
  # directory. Release a small verified observation after retrieval commits
  # exposure; do not advertise an inaccessible proposer-workspace file.
  @doc "Projects selected notes into the lesson store."
  @spec project(store :: Lessons.t(), notes :: [map()]) :: {:ok, [map()]} | {:error, term()}
  def project(store, notes) do
    Enum.reduce_while(notes, {:ok, []}, fn note, {:ok, projected} ->
      with {:ok, lesson} <- Lessons.read(store, note["id"]),
           true <- lesson.sha256 == note["sha256"],
           [encoded] <- Map.values(lesson.artifacts),
           {:ok, bytes} <- Base.decode64(encoded),
           {:ok, record} <- Contract.decode(bytes),
           {:ok, observation} <- observation(record, lesson) do
        view = note |> Map.delete("evidence_file") |> Map.put("source_observation", observation)
        {:cont, {:ok, projected ++ [view]}}
      else
        _unavailable -> {:halt, {:error, :learning_observation_unavailable}}
      end
    end)
  end

  defp observation(record, %{provenance: %{"capture_sha256" => digest}} = lesson) do
    with :ok <- Capture.verify(record),
         true <- record["scope"] == lesson.scope and record["sha256"] == digest do
      {:ok,
       Map.take(record, ~w(kind task_correctness sha256))
       |> Map.put("command", excerpt(record["command"]))
       |> Map.put(
         "observed_exit_statuses",
         record["observations"] |> Enum.take(8) |> Enum.map(& &1["exit_status"])
       )}
    end
  end

  defp observation(record, %{provenance: %{"refinement_sha256" => digest}, binding: binding}) do
    with :ok <- Refinement.verify(record), true <- record["sha256"] == digest do
      {:ok,
       %{
         "kind" => "task_local_refinement",
         "sha256" => digest,
         "task_correctness" => "unassessed",
         "transfer" => "unassessed",
         "decision" => record["decision"],
         "guidance" => guidance(record, binding["model"])
       }}
    end
  end

  defp observation(_record, _lesson), do: {:error, :unsupported_observation}

  # The generic excerpt can end halfway through a warning, before the
  # instruction even starts. Reconstruct a complete change from the retained
  # bytes, including for earlier receipts. Never execute it on a later task.
  @doc "Extracts model guidance supported by the recorded observation."
  @spec guidance(receipt :: map(), model :: String.t()) :: map()
  def guidance(receipt, model) do
    with %{"options" => %{"reasoning_effort" => effort}} when is_binary(effort) <-
           receipt["selected_profile"],
         {:ok, change} <- TaskLocal.verified_delta(receipt, model, effort) do
      if byte_size(JSON.encode!(change)) <= 512,
        do: change,
        else: %{"withheld" => "change_exceeds_note_limit"}
    else
      _unsupported -> %{"withheld" => "unsupported_change"}
    end
  end

  defp excerpt(nil), do: nil

  defp excerpt(command),
    do: command |> String.slice(0, 128) |> String.replace(~r/[\p{Cc}\p{Cf}]/u, " ")
end
