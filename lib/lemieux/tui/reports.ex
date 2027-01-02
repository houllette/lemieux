if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Reports do
    @moduledoc """
    Run local reads off the input loop. A report belongs to the view that
    requested it, so Escape can release the composer immediately. Sharing a
    session ID alone is insufficient when the same command is opened twice.
    """

    alias Lemieux.Conversation
    alias Lemieux.TUI
    alias Lemieux.TUI.{Choices, CommandResult, Inspector, Lifecycle, Modal, Transcript}

    @type result :: {:panel, [{String.t(), [map()]}]} | {:rows, list()} | {:error, String.t()}

    @doc "Open a cancellable loading view and collect the report outside the input loop."
    @spec read(state :: TUI.t(), title :: String.t(), work :: (-> result())) :: TUI.t()
    def read(state, title, work) do
      app = self()
      token = make_ref()
      Lifecycle.start_work(state, fn -> send(app, {:inspector_result, token, run(work)}) end)
      Inspector.waiting(state, title, "Reading #{String.downcase(title)}…", token)
    end

    defp run(work) do
      work.()
    catch
      :exit, _ -> {:error, "The session did not answer. Try again when it is available."}
    end

    @doc false
    @spec loaded(state :: TUI.t(), token :: reference(), result :: result()) :: TUI.t()
    def loaded(state, token, result) do
      if Inspector.waiting?(state, token), do: show(state, state.modal.title, result), else: state
    end

    defp show(state, title, {:panel, sections}) do
      policy = Choices.command_policy(state)

      available =
        for {tab, rows} <- sections do
          {tab, Enum.flat_map(rows, &visible(&1, policy))}
        end

      Inspector.open(state, title, available)
    end

    defp show(state, _title, {:rows, rows}), do: Transcript.append_rows(Modal.close(state), rows)

    defp show(state, title, {:error, reason}),
      do: CommandResult.put(Modal.close(state), title, reason, tone: :warning)

    # An operation may be hidden without hiding the underlying fact.
    # Apply the live host policy on the UI process, after the read finishes.
    defp visible(%{requires: action} = row, policy) do
      if Conversation.command_decision(policy, action) == :allow,
        do: visible(Map.delete(row, :requires), policy),
        else: []
    end

    defp visible(%{fill_action: action} = row, policy) do
      if Conversation.command_decision(policy, action) == :allow,
        do: [row],
        else: [Map.delete(row, :fill)]
    end

    defp visible(row, _), do: [row]

    @doc "Offer the original, copyable text representation alongside structured fields."
    @spec text(text :: String.t()) :: {String.t(), [map()]}
    def text(text),
      do: {"Text", [%{label: "Text", summary: "Copy", detail: [{:raw, text}], copy: text}]}
  end
end
