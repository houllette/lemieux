if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.ReviewReport do
    @moduledoc "Browse the last model-reported findings without feeding them back into the session."
    alias Lemieux.TUI
    alias Lemieux.TUI.{Inspector, Screen, Transcript}

    @doc false
    @spec open(state :: TUI.t(), report :: map()) :: TUI.t()
    def open(%{modal: nil} = state, report) do
      {summary, rows} = findings(report)
      target = text(report["target"], "Unknown target")
      source = text(report["diff_sha256"], "Unknown digest")
      json = JSON.encode!(report)

      overview = %{
        label: "Summary",
        summary: target,
        detail: [
          {:focus, "#{target} · #{count(rows, report)}"},
          {:activity, "Model reported · #{text(report["status"], "unknown")}"},
          {:text, summary},
          {:hint, "Diff SHA-256"},
          {:raw, source}
        ]
      }

      raw = %{label: "Raw JSON", summary: target, detail: [{:raw, json}], copy: json}

      Inspector.open(state, "Review report", [
        {"Summary", [overview]},
        {"Findings", rows},
        {"Raw JSON", [raw]}
      ])
    end

    def open(state, _report),
      do: Transcript.say(state, :lmx, "Review report ready. Open it with /review report.")

    defp count([_], %{"status" => "validated"}), do: "1 finding"
    defp count(items, %{"status" => "validated"}), do: "#{length(items)} findings"
    defp count(_, _), do: "No validated findings"

    defp findings(%{
           "status" => "validated",
           "value" => %{"summary" => message, "findings" => items}
         })
         when is_binary(message) and is_list(items) do
      rows = items |> Enum.flat_map(&finding/1) |> Enum.sort_by(& &1.label)
      {Screen.printable(message), rows}
    end

    defp findings(report) do
      reason = text(report["reason"], "missing structured result")

      {"The response failed validation (#{reason}). Read the original response in the transcript.",
       []}
    end

    defp finding(%{
           "severity" => severity,
           "file" => path,
           "line" => line,
           "explanation" => explanation,
           "evidence" => evidence
         })
         when severity in ~w(P0 P1 P2 P3) and is_binary(path) and is_integer(line) and
                is_binary(explanation) and is_list(evidence) do
      label = "#{severity} · #{Screen.printable(path)}:#{line}"
      role = if severity in ["P0", "P1"], do: :warning, else: :focus
      evidence = Enum.filter(evidence, &is_binary/1)
      body = Screen.printable(explanation)

      [
        %{
          label: label,
          summary: body,
          role: role,
          search: Enum.join(evidence, " "),
          detail:
            [{role, label}, {:text, body}, {:prompt, "Evidence · model reported"}] ++
              Enum.map(evidence, &{:raw, &1}),
          copy: Enum.join([label, explanation | evidence], "\n")
        }
      ]
    end

    defp finding(_item), do: []

    defp text(value, _) when is_binary(value), do: Screen.printable(value)
    defp text(_, fallback), do: fallback
  end
end
