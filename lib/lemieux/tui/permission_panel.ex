if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.PermissionPanel do
    @moduledoc """
    Compare approval modes without changing them. A choice fills an editable
    command, which goes through the same parser and policy as a typed change.
    Remembered rules have a separate repository lifetime.
    """

    alias Lemieux.Conversation.Dispatch
    alias Lemieux.Environment.Sandbox
    alias Lemieux.Extensions.Permissions
    alias Lemieux.TUI
    alias Lemieux.TUI.{CommandResult, Reports, Screen}

    @modes %{
      ask: "Ask before changing files, running commands or accessing external services.",
      read_only: "Refuse changes unless an allow rule names them.",
      accept_edits: "Allow edits in this workspace. Commands still ask.",
      auto:
        "Allow workspace edits, sandboxed commands and limited public browsing. Other actions can still ask.",
      full_auto: "Run without approval prompts. Deny rules still apply."
    }

    @doc "Show the active mode first, with remembered rules and the current sandbox status."
    @spec open(state :: TUI.t(), host :: Dispatch.t()) :: TUI.t()
    def open(state, %{permissions: nil}) do
      CommandResult.put(state, "Permissions", "Off · tool calls run without asking",
        hint: "Start with --permission-mode ask to enable approval prompts",
        tone: :warning
      )
    end

    def open(state, host) do
      Reports.read(state, "Permissions", fn ->
        handle = host.permissions
        active = Permissions.mode(handle)
        sandboxed? = Sandbox.sandboxed?(Dispatch.environment(host))
        rules = Permissions.remembered(handle)
        modes = [active | Permissions.modes() -- [active]]

        {:panel,
         [
           {"Modes", Enum.map(modes, &mode(&1, active, sandboxed?))},
           {"Rules", remembered(rules, handle)}
         ]}
      end)
    end

    defp mode(mode, active, sandboxed?) do
      name = String.replace(Permissions.label(mode), " ", "-")
      label = if mode == active, do: "Current", else: "Next tool call"
      policy = {:set_permission_mode, Atom.to_string(mode)}
      summary = if mode == active, do: label, else: @modes[mode]

      row = %{
        label: name,
        summary: summary,
        role: if(mode == :full_auto, do: :warning, else: :text),
        detail: [
          {:focus, "#{name} · #{label}"},
          {:text, @modes[mode]},
          {:activity, if(sandboxed?, do: "OS sandbox active", else: "No OS sandbox")},
          {:hint, "Changing mode leaves the OS sandbox unchanged."}
        ]
      }

      if mode == active do
        row
      else
        command = "/permissions " <> name

        Map.merge(row, %{
          requires: policy,
          fill: command,
          detail: row.detail ++ [{:answer, "Fill #{command} to review"}]
        })
      end
    end

    defp remembered(rules, handle) do
      scope =
        if handle.store,
          do: "This repository · shared across sessions",
          else: "This session has no rule store"

      overview = %{
        label: "Always allowed",
        summary: "#{length(rules)} remembered",
        detail: [
          {:focus, "Always allowed · #{length(rules)} remembered"},
          {:activity, scope},
          {:text, "Deny rules still take precedence."}
        ]
      }

      [overview | Enum.map(rules, &rule/1)]
    end

    defp rule(text) do
      value = Screen.printable(text)

      row = %{
        label: value,
        summary: "Always allowed",
        detail: [
          {:focus, "Always allowed in this repository"},
          {:raw, value},
          {:hint, "Forgetting a rule removes this exception for all sessions sharing the file."}
        ]
      }

      if text == value do
        Map.merge(row, %{
          fill: "/permissions forget " <> text,
          fill_action: {:forget_permission, text}
        })
      else
        row
      end
    end
  end
end
