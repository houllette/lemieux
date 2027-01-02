if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.ReviewReport do
    @moduledoc "Browse the last model-reported findings without feeding them back into the session."
    alias Lemieux.Extensions.Workflow.ReviewResult
    alias Lemieux.TUI

    alias Lemieux.TUI.{
      CommandResult,
      Inspector,
      Responsive,
      Screen,
      Transcript,
      TranscriptSpacing
    }

    @doc false
    @spec present(state :: TUI.t(), report :: term()) :: TUI.t()
    def present(state, report) do
      {answer, older} = Enum.split_while(state.lines, &match?({:model, _}, &1))

      case project(Enum.reverse(answer), report) do
        [{:command, _}] = rows ->
          result = TranscriptSpacing.newest_first(rows, List.first(older))
          Transcript.splice(state, [], answer, result, older)

        _unmatched ->
          state
      end
    end

    # A JSON example in an ordinary answer must stay literal. Only the
    # workflow's validated result can replace its own matching response.
    # This projection is shared by live delivery and replay, leaving the
    # durable text intact for copy, export and later model turns.
    @doc false
    @spec project(answer :: list(), report :: term()) :: list()
    def project(
          answer,
          %{
            "status" => "validated",
            "value" => %{"summary" => summary, "findings" => items}
          } = report
        )
        when is_binary(summary) and is_list(items) do
      with true <- Enum.all?(answer, &match?({:model, _}, &1)),
           true <- ReviewResult.matches?(report, Enum.map_join(answer, "\n", &elem(&1, 1))),
           {message, rows} <- findings(report),
           true <- length(rows) == length(items) do
        [receipt(report, message, rows)]
      else
        _unmatched -> answer
      end
    end

    def project(answer, _report), do: answer

    defp receipt(report, summary, rows) do
      target = text(report["target"], "Unknown target")
      details = if summary == "", do: [], else: [{"Summary", Responsive.fit(summary, 240)}]

      CommandResult.row("Review", "#{target} · #{count(rows, report)}",
        fields: details ++ first_finding(rows),
        hint: "Model reported · /review report for details · /review end to exit"
      )
    end

    defp first_finding([]), do: []

    defp first_finding([first | _]),
      do: [{"First", Responsive.fit("#{first.label} · #{first.summary}", 160)}]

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
