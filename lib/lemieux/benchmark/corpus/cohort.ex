defmodule Lemieux.Benchmark.Corpus.Cohort do
  @moduledoc """
  **Experimental.** Not part of the stable public API.

  Checks the prospective feedback supply gate in roadmap V2.

  Use a private ledger for one registered source. The denominator comes from
  first revisions in that ledger. Reviewing only convenient cases would make
  an unusable source look productive. Later interpretations cannot move an
  item to the end or count it twice. Keep the registration, ordered decisions
  and promoted fixtures locally. Only the aggregate leaves this module.

  The owner must establish provenance, register the source before collection,
  record honest wall times and inspect the meaning of each failure. A digest
  can detect drift but cannot authenticate a reviewer or detect omitted files.
  Even a passing cohort remains exposed development evidence.
  """

  alias Lemieux.Benchmark.Corpus.Review
  alias Lemieux.Benchmark.Task
  alias Lemieux.Contract
  alias Lemieux.Feedback
  alias Lemieux.Feedback.Store

  @size 20
  @reasons ~w(unsupported unverifiable subjective duplicate unrelated stale incorrect unsafe scope infrastructure)

  @doc "Checks a chronological prefix of decisions and the corresponding promoted tasks."
  @spec report(
          store :: Store.t(),
          start :: DateTime.t(),
          decisions :: [map()],
          tasks :: [Task.t()]
        ) ::
          {:ok, map()} | {:error, atom()}
  def report(store, %DateTime{} = start, decisions, tasks)
      when is_list(decisions) and is_list(tasks) do
    with {:ok, items} <- items(store, start),
         :ok <- consecutive(items, decisions),
         {:ok, rows} <- reviews(items, decisions, tasks) do
      result = summary(length(items), rows)
      {:ok, Map.put(result, "sha256", Contract.digest(result))}
    end
  end

  def report(_store, _start, _decisions, _tasks), do: {:error, :invalid_cohort}

  defp items(store, start) do
    with {:ok, ids} <- Store.list_feedback(store),
         records when is_list(records) <- Enum.reduce_while(ids, [], &read(store, &1, &2)) do
      first =
        records
        |> Enum.filter(&(DateTime.compare(hd(&1).created_at, start) != :lt))
        |> Enum.sort_by(&{DateTime.to_unix(hd(&1).created_at, :microsecond), hd(&1).id})
        |> Enum.take(@size)

      {:ok, first}
    else
      _ -> {:error, :unreadable_feedback}
    end
  end

  defp read(store, id, acc) do
    case Store.read(store, id) do
      {:ok, [%Feedback{revision: 1, id: ^id} | _] = revisions} -> {:cont, [revisions | acc]}
      _ -> {:halt, :unreadable}
    end
  end

  defp consecutive(items, decisions) do
    prefix = Enum.take(items, length(decisions))

    if length(decisions) == length(prefix) and
         Enum.zip_with(prefix, decisions, &matches?/2) |> Enum.all?(),
       do: :ok,
       else: {:error, :nonconsecutive_feedback}
  end

  defp matches?([%{id: id} | _], %{"id" => id}), do: true
  defp matches?(_, _), do: false

  defp reviews(items, decisions, tasks) do
    index = Map.new(tasks, &{&1.id, &1})

    Enum.zip(items, decisions)
    |> Enum.reduce_while({:ok, []}, fn {revisions, decision}, {:ok, acc} ->
      with {:ok, seconds} <- elapsed(decision, hd(revisions), acc),
           {:ok, row} <- review(decision, revisions, index, seconds),
           false <- duplicate?(row, acc) do
        {:cont, {:ok, [Map.put(row, :decided_at, decision["decided_at"]) | acc]}}
      else
        _ -> {:halt, {:error, :invalid_review_decision}}
      end
    end)
  end

  defp duplicate?(%{fixture: digest}, acc), do: Enum.any?(acc, &(Map.get(&1, :fixture) == digest))
  defp duplicate?(_rejected, _acc), do: false

  defp elapsed(decision, item, acc) do
    with %{"type" => type, "id" => id}
         when type in ["model", "human"] and is_binary(id) <- decision["reviewer"],
         true <- String.trim(id) != "",
         true <- decision["feedback_sha256"] == Contract.digest(Feedback.to_map(item)),
         {:ok, opened, _} <- timestamp(decision["opened_at"]),
         {:ok, closed, _} <- timestamp(decision["decided_at"]),
         true <- DateTime.compare(opened, item.created_at) != :lt,
         true <- ordered?(opened, acc),
         us when us > 0 <- DateTime.diff(closed, opened, :microsecond) do
      {:ok, us / 1_000_000}
    else
      _ -> :invalid
    end
  end

  defp timestamp(value) when is_binary(value), do: DateTime.from_iso8601(value)
  defp timestamp(_), do: :invalid

  defp ordered?(_opened, []), do: true

  defp ordered?(opened, [previous | _]) do
    {:ok, closed, _} = timestamp(previous.decided_at)
    DateTime.compare(opened, closed) != :lt
  end

  defp review(%{"status" => "rejected", "reason" => reason}, _item, _tasks, _seconds)
       when reason in @reasons, do: {:ok, %{reason: reason}}

  defp review(%{"status" => "approved", "class" => class} = decision, revisions, tasks, seconds)
       when class in ["mechanical", "environmental"] do
    with %Task{metadata: meta} = task <- tasks[decision["case_id"]],
         %{"status" => "promoted", "verification_review" => %{"sha256" => digest}} <- meta,
         true <- digest == decision["review_sha256"],
         true <- Enum.any?(revisions, &drafted_from?(&1, meta, class)),
         :ok <- Review.verify_regression(task) do
      {:ok, %{seconds: seconds, fixture: meta["verification_review"]["fixture_digest"]}}
    else
      _ -> :invalid
    end
  end

  defp review(_decision, _item, _tasks, _seconds), do: :invalid

  # The first revision anchors the denominator. A later classification can
  # justify a draft, but it must be part of the same immutable history.
  defp drafted_from?(revision, meta, class) do
    revision.id == meta["feedback_id"] and revision.verifiability["class"] == class and
      Contract.digest(Feedback.to_map(revision)) == meta["feedback_revision_sha256"]
  end

  defp summary(observed, rows) do
    times = for %{seconds: elapsed} <- rows, do: elapsed
    reasons = for %{reason: reason} <- rows, do: reason
    median = median(Enum.sort(times))

    status =
      cond do
        length(rows) < @size -> "open"
        length(times) >= 10 and median <= 1800 -> "passed"
        true -> "missed"
      end

    %{
      "kind" => "feedback_cohort/v1",
      "status" => status,
      "observed" => observed,
      "pending" => observed - length(rows),
      "remaining" => @size - observed,
      "approved" => length(times),
      "median_approved_seconds" => median,
      "rejections" => Enum.frequencies(reasons),
      "independent_confirmation" => false
    }
  end

  defp median([]), do: nil

  defp median(times) do
    count = length(times)
    (Enum.at(times, div(count, 2)) + Enum.at(times, div(count - 1, 2))) / 2
  end
end
