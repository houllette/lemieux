defmodule InferenceTrial.CI do
  @moduledoc """
  Two independent jobs on the same change. The reference diagnosis
  follows a declared triage policy, with a successful or broken base,
  retries on other revisions and occasional missing reruns. The grader
  requires the arithmetic, both diagnoses and the exact supporting lines.
  """
  alias InferenceTrial.Fixtures

  @pairs [
    {"backoff", "NEW", "FLAKY"},
    {"inverted", "FLAKY", "NEW"},
    {"before", "OLD", "FLAKY"},
    {"unconfirmed", "NEW", "UNKNOWN"},
    {"coincident", "NEW", "NEW"},
    {"inconclusive", "UNKNOWN", "OLD"}
  ]

  @spec cases(variant :: non_neg_integer()) :: [map()]
  def cases(v) do
    for {{name, retry, queue}, i} <- Enum.with_index(@pairs) do
      target = "build-#{307 + 13 * v + i}"
      limit = 320 + 17 * v + 24 * i
      delta = 90 + 47 * v - 7 * i
      backoff = "FAIL cap=#{limit}ms delay=#{limit + delta}ms"

      logs = %{
        "retry.log" => events(target, retry, backoff, i),
        "queue.log" => events(target, queue, "FAIL timeout waiting for queue after 2400ms", 6 - i)
      }

      lines = Map.new(logs, fn {file, values} -> {file, Map.keys(values) |> Enum.sort()} end)
      refs = for {file, ids} <- lines, id <- ids, do: "#{file}:#{id}"

      files =
        Map.new(logs, fn {file, records} ->
          body = Enum.map_join(1..224, "\n", &line(records, &1, target))
          {file, body}
        end)

      prompt = """
      Triage retry.log and queue.log for #{target}. Use the BASE outcome and the attempts
      for this build only. The jobs are independent. A failure followed by a pass is FLAKY.
      If the failure repeats, classify it NEW when BASE passed or OLD when BASE failed.
      Without a second attempt for that build use UNKNOWN. Compute how many milliseconds
      the first retry.log delay exceeded its cap. Return just a JSON object with two keys.
      Put RETRYLABEL/EXCESS/QUEUELABEL under "answer" as one string with uppercase labels
      and digits. For "sources" give an array of unique filename:line strings citing
      both BASE lines and the attempt lines for #{target}. Exclude other builds.
      """

      Fixtures.task(name, "logs", prompt, "#{retry}/#{delta}/#{queue}", files)
      |> Map.merge(%{lines: lines, refs: refs, variant: v})
    end
  end

  defp events(target, label, cause, i) do
    base = if label == "OLD", do: "FAIL", else: "PASS"
    records = %{(15 + i) => "BASE #{base}", (103 - i) => "#{target} attempt 1 #{cause}"}

    case label do
      "UNKNOWN" -> records
      "FLAKY" -> Map.put(records, 185 + i, "#{target} attempt 2 PASS")
      _ -> Map.put(records, 185 + i, "#{target} attempt 2 #{cause}")
    end
  end

  defp line(_, 73, target), do: "#{target}0 attempt 1 FAIL cap=350ms delay=450ms"
  defp line(_, 206, target), do: "#{target}0 attempt 2 PASS"

  defp line(records, i, _) do
    Map.get_lazy(records, i, fn ->
      if rem(i - 1, 28) in 3..9 do
        "sealed partition #{i + 400} with checksum #{i * 193}"
      else
        "heartbeat: processed a batch of archived artifacts"
      end
    end)
  end
end
