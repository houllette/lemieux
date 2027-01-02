if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.VerifyReport do
    @moduledoc "Show the configured project check and distinguish a skipped turn from a checked one."

    alias Lemieux.Conversation.Command.Verify
    alias Lemieux.TUI
    alias Lemieux.TUI.{CommandResult, Reports}

    @doc false
    @spec open(state :: TUI.t()) :: TUI.t()
    def open(%{session: nil} = state),
      do: CommandResult.put(state, "Verify", "No session is running", tone: :warning)

    def open(%{session: session} = state) do
      Reports.read(state, "Verify", fn ->
        with {:ok, report} <- Verify.report(session), do: present(report)
      end)
    end

    @doc false
    @spec present(report :: Verify.report()) :: Reports.result()
    def present(report) do
      state = if report.enabled, do: "On", else: "Off"
      configured = if report.command == "auto", do: "Automatic discovery", else: report.command
      fields = [{"Check", configured}] ++ last(report.last) ++ previous(report.previous)
      hint = if report.enabled, do: "Runs after edits", else: "Automatic checks are off"
      text = Verify.format(report)

      if byte_size(text) + byte_size(configured) > 350 or length(fields) > 5 do
        row = %{
          label: "Check",
          summary: state,
          detail:
            [{:focus, "Verify · #{state}"}] ++
              Enum.map(fields, fn {key, value} -> {:field, key, value} end) ++ [{:hint, hint}]
        }

        {:panel, [{"Overview", [row]}, Reports.text(text)]}
      else
        {:rows, [CommandResult.row("Verify", state, fields: fields, hint: hint)]}
      end
    end

    defp last(nil), do: [{"Last", "No check recorded"}]

    defp last(check) do
      status = check["status"] || "ran"

      result =
        [
          String.capitalize(status),
          check["command"],
          elapsed(check["duration_ms"]),
          check["reason"]
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" · ")

      [{"Last", result} | browser(check["browser"])]
    end

    defp elapsed(ms) when is_integer(ms), do: "#{ms} ms"
    defp elapsed(_), do: nil

    defp browser(%{"build" => build, "artifacts" => refs}) when is_list(refs) do
      paths = for %{"locator" => path} <- refs, is_binary(path), do: {"File", path}
      [{"Build", to_string(build)} | paths]
    end

    defp browser(_), do: []

    defp previous(%{"browser" => _} = check) do
      [{"Last", result} | evidence] = last(check)
      [{"Prior", result} | evidence]
    end

    defp previous(%{"status" => "unavailable", "reason" => reason}),
      do: [{"Prior", "Unavailable · " <> reason}]

    defp previous(_), do: []
  end
end
