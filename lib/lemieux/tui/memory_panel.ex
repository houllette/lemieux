if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.MemoryPanel do
    @moduledoc """
    Compare instruction destinations without reading or editing their contents.
    Choosing one prepares a line in the composer. Only the command's normal
    append path can write it and add its next-turn note.
    """

    alias Lemieux.Conversation.Command.Memory
    alias Lemieux.Conversation.Dispatch
    alias Lemieux.TUI
    alias Lemieux.TUI.Reports

    @doc "Compare instruction paths, showing the requested scope first without opening either file."
    @spec open(state :: TUI.t(), host :: Dispatch.t(), scope :: :personal | :project) :: TUI.t()
    def open(state, host, scope) do
      Reports.read(state, "Memory", fn ->
        order = if scope == :project, do: [:project, :personal], else: [:personal, :project]
        rows = Enum.map(order, &destination(&1, Memory.path(host, &1)))
        {:panel, [{"Instructions", rows}]}
      end)
    end

    defp destination(:personal, nil) do
      %{
        label: "Personal",
        summary: "Unavailable",
        requires: {:memory, :personal, ""},
        detail: [
          {:warning, "Personal instructions are unavailable"},
          {:text,
           "This session skips personal files. No line will be saved to your home directory."}
        ]
      }
    end

    defp destination(scope, path) do
      {title, summary, command, notice} = describe(scope)

      %{
        label: title,
        summary: summary,
        requires: {:memory, scope, ""},
        fill_action: {:memory, scope, "TEXT"},
        fill: command,
        copy: path,
        detail: [
          {:focus, "#{title} · #{summary}"},
          {:field, "File", path},
          {:text, notice},
          {:activity, "Used next turn and at session startup."},
          {:hint, "Fill the command, type a line, then send it to append."}
        ]
      }
    end

    defp describe(:personal),
      do: {"Personal", "Across projects", "/memory ", "Keep a preference for your own sessions."}

    defp describe(:project),
      do: {"Project", "This repository", "/memory --project ", "This file can be shared in Git."}
  end
end
