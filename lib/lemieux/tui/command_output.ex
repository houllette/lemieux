if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.CommandOutput do
    @moduledoc """
    Preserve the command name through the shared dispatcher's text callbacks.
    These outcomes belong to the terminal. The shared conversation still
    records its effects, including notes that must accompany the next prompt.
    """
    alias Lemieux.Conversation.{Command, Dispatch}
    alias Lemieux.TUI
    alias Lemieux.TUI.CommandResult

    @local [
      Command.A2A,
      Command.AgentMemory,
      Command.Attach,
      Command.Copy,
      Command.Delegate,
      Command.Detach,
      Command.Effort,
      Command.Export,
      Command.Fast,
      Command.Memory,
      Command.Model,
      Command.Permissions,
      Command.Plan,
      Command.Priority,
      Command.Provider,
      Command.Redo,
      Command.Reflect,
      Command.Refresh,
      Command.Retry,
      Command.Review,
      Command.Rewind,
      Command.Undo,
      Command.Unsteer,
      Command.Verify
    ]

    @doc "Built-ins and the optional commands supplied by lmx itself."
    @spec shipped?(module :: module()) :: boolean()
    def shipped?(module) do
      module in Command.Builtin.all() or module in Command.Builtin.elixir() or
        module in [Command.A2A, Command.AgentMemory, Command.Browser, Command.Team]
    end

    @doc "Local output already identifies the command. Keep user-authored prompts in chat."
    @spec local?(commands :: [module()], effect :: term()) :: boolean()
    def local?(_, {:plan, "export " <> _}), do: true
    def local?(_, {:plan, topic}), do: topic in ["", "show", "end", "edit", "export"]
    def local?(_, {:review, target}), do: target in ["report", "end"]
    def local?(commands, effect), do: Command.owner(commands, effect) in @local

    @doc "Keep an asynchronous text reply tied to the session that requested it."
    @spec host(host :: Dispatch.t(), effect :: term()) :: Dispatch.t()
    def host(host, effect) do
      case Command.owner(host.commands, effect) do
        nil ->
          host

        module ->
          label = "/" <> Command.spec!(module).name
          host = if module in @local, do: labeled(host, label), else: host
          with_result(host, label, module)
      end
    end

    @doc "Route immediate host messages to labeled rows in the local transcript."
    @spec labeled(host :: Dispatch.t(), label :: String.t()) :: Dispatch.t()
    def labeled(host, label), do: %{host | say: &CommandResult.put(&1, label, &2)}

    # Install the result callback only for a resolved command. An extension
    # keeps its existing :say and :run behavior unless it explicitly supplies
    # a structured value. Deferred answers retain their original session.
    defp with_result(host, label, module) do
      run = host.run
      origin = {host.session, host.id}

      %{
        host
        | result: &CommandResult.put(&1, label, &2, hint: &3),
          run: fn state, work ->
            run.(state, fn ->
              case work.() do
                {:said, text}
                when module in [Command.Plan, Command.Review, Command.Verify, Command.AgentMemory] ->
                  {:command_answer, {origin, label, text}}

                {:command_result, _text, value, hint} ->
                  {:command_answer, {origin, label, value, hint}}

                message ->
                  message
              end
            end)
          end
      }
    end

    @doc "Show a completed command's reply only in the session that requested it."
    @spec answer(state :: TUI.t(), reply :: tuple()) :: TUI.t()
    def answer(%{session: session, id: id} = state, {{session, id}, label, value, hint}),
      do: CommandResult.put(state, label, value, hint: hint)

    def answer(%{session: session, id: id} = state, {{session, id}, label, text}),
      do: CommandResult.put(state, label, text)

    def answer(state, _), do: state

    @doc "Replace only the prose of a typed event, retaining all non-display effects."
    @spec present(state :: TUI.t(), event :: term(), effects :: list()) :: {TUI.t(), list()}
    def present(state, event, effects) do
      case label(event) do
        nil ->
          {state, effects}

        label ->
          {messages, rest} = Enum.split_with(effects, &match?({:say, _}, &1))
          {render(state, event, label, messages), rest}
      end
    end

    defp label({:memory_saved, _, _}), do: "/memory"
    defp label({:refresh_result, _}), do: "/refresh"
    defp label({:retry_result, _}), do: "/retry"
    defp label({:compaction_result, _}), do: "/compact"
    defp label({:reflection_result, _}), do: "/reflect"
    defp label({:opportunities_result, _}), do: "/reflect"
    defp label({:feedback_result, _}), do: "/feedback"
    defp label({:bug_report_result, _}), do: "/feedback"
    defp label({:bug_submit_result, _}), do: "/feedback"
    defp label({:export_result, _}), do: "/export"
    defp label({:undo_result, {:ok, %{action: :redo}}}), do: "/redo"
    defp label({:undo_result, {:error, :nothing_to_redo}}), do: "/redo"
    defp label({:undo_result, _}), do: "/undo"
    defp label({:rewind_result, _}), do: "/rewind"
    defp label({:model_changed, _, _}), do: "Model"
    defp label({:reasoning_effort_changed, _, _}), do: "Effort"
    defp label({:priority_changed, _, _}), do: "Priority"
    defp label(_), do: nil

    defp render(state, {kind, _, value}, label, _)
         when kind in [:model_changed, :reasoning_effort_changed],
         do: CommandResult.put(state, label, value)

    defp render(state, {:retry_result, :ok}, label, _),
      do: CommandResult.put(state, label, "Retrying the failed request")

    defp render(state, {:compaction_result, {:error, :nothing_to_do}}, label, [{:say, text}]),
      do: CommandResult.put(state, label, text)

    defp render(state, {:feedback_result, {:ok, id}}, label, _) do
      CommandResult.put(state, label, "Note captured",
        fields: [{"ID", id}],
        hint: "Saved outside this conversation"
      )
    end

    defp render(state, {:bug_submit_result, {:ok, url}}, label, _),
      do: CommandResult.put(state, label, "Bug report submitted", fields: [{"Issue", url}])

    defp render(state, {:opportunities_result, {:ok, []}}, label, _) do
      CommandResult.put(state, label, "No feedback recorded",
        hint: "No suggestions met the evidence requirements"
      )
    end

    defp render(state, {:opportunities_result, {:ok, ids}}, label, _) do
      count = length(ids)
      noun = if count == 1, do: "opportunity", else: "opportunities"

      CommandResult.put(state, label, "#{count} #{noun} recorded",
        fields: [{"Feedback", Enum.join(ids, "\n")}]
      )
    end

    defp render(state, {:memory_saved, path, _}, label, _),
      do: CommandResult.put(state, label, path, hint: "Saved · later sessions read it at startup")

    defp render(state, {:export_result, {:ok, path}}, label, _),
      do:
        CommandResult.put(state, label, path, hint: "Saved a Markdown copy of this conversation")

    defp render(state, {:undo_result, {:ok, report}}, label, _),
      do: checkpoint(state, report, label)

    defp render(state, {:rewind_result, {:ok, [_ | _] = reports}}, label, _) do
      {earlier, [last]} = Enum.split(reports, -1)
      state = Enum.reduce(earlier, state, &checkpoint(&2, &1, label, :earlier))
      checkpoint(state, last, label)
    end

    defp render(state, event, label, messages) do
      tone = if match?({_, {:error, _}}, event), do: :warning, else: :normal

      Enum.reduce(messages, state, fn {:say, text}, state ->
        CommandResult.put(state, label, text, tone: tone)
      end)
    end

    defp checkpoint(state, report, label, position \\ :last) do
      {items, hint} = Command.Undo.sections(report, position)

      warning? =
        Enum.any?(
          [:conflicts, :uncertain, :unrestorable, :not_undone],
          &(Map.get(report, &1, []) != [])
        )

      CommandResult.put(state, label, Enum.join(items, "\n"),
        hint: if(hint != "", do: String.trim_leading(hint, " · ")),
        tone: if(warning?, do: :warning, else: :normal)
      )
    end
  end
end
