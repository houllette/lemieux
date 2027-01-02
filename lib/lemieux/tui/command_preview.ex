if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.CommandPreview do
    @moduledoc """
    Choices for bare commands that send a request or write a file.

    The parser still owns explicit command lines. A preview keeps the original
    conversation until confirmation, particularly for reflection, whose
    parser records the mode of an upcoming turn. Rows carry the precise effect
    to dispatch, never an example re-parsed from a label or search query.
    """

    alias Lemieux.Conversation
    alias Lemieux.Conversation.Command
    alias Lemieux.TUI
    alias Lemieux.TUI.{Choices, Effects, Inspector, Modal, Transcript}

    @bare %{
      "/review" => {Command.Review, {:review, "working"}},
      "/reflect" => {Command.Reflect, {:reflect, :assessment}},
      "/export" => {Command.Export, {:export, nil}}
    }

    @doc false
    @spec detect(state :: TUI.t(), typed :: String.t(), effects :: list()) :: tuple() | nil
    def detect(%{conversation: %{feedback: nil} = conversation}, typed, [effect]) do
      with "/" <> name = line <- String.trim(typed),
           {module, ^effect} <- @bare[line],
           ^module <- Command.find(conversation.commands, name) do
        effect
      else
        _ -> nil
      end
    end

    def detect(_, _, _), do: nil

    @doc false
    @spec open(state :: TUI.t(), effect :: tuple()) :: TUI.t()
    def open(state, effect) do
      policy = Choices.command_policy(state)

      with :allow <- Conversation.command_decision(policy, effect),
           true <- is_pid(state.session) do
        {title, section, rows} = choices(state, effect)
        permitted = Enum.filter(rows, &permitted?(&1, policy))
        Inspector.open(state, title, [{section, permitted}], compact?: true)
      else
        {:deny, why} -> Transcript.say(state, :lmx, why)
        false -> Transcript.say(state, :lmx, "No session is running.")
      end
    end

    defp permitted?(%{run: {effect, _}}, policy),
      do: Conversation.command_decision(policy, effect) == :allow

    defp permitted?(%{fill: _}, _), do: true

    defp choices(state, {:export, nil}) do
      path = Command.Export.default_path(state.id, Effects.export_dir(state.feedback_opts))

      {"Export", "Markdown",
       [
         %{
           label: "Save a copy",
           summary: "New Markdown file",
           detail: [
             {:focus, "Save this conversation as Markdown"},
             {:field, "File", path},
             {:hint,
              "Creates a new file. Existing files stay untouched. Check for private details before sharing."}
           ],
           run: {{:export, path}, "Save"}
         },
         %{
           label: "Choose path",
           summary: "Edit /export PATH",
           detail: [
             {:focus, "Choose a different location"},
             {:text, "Enter a path relative to the workspace or an absolute path."},
             {:answer, "/export notes/session.md"},
             {:hint, "Submitting the edited line writes the file."}
           ],
           fill: "/export "
         }
       ]}
    end

    defp choices(state, {:reflect, :assessment}) do
      {"Reflect", "Session",
       [
         %{
           label: "Assessment",
           summary: "Advice only",
           detail: [
             {:focus, "Assessment"},
             {:text,
              "Ask the model to review this session and suggest improvements. Adds a turn without saving feedback."},
             {:activity, "Uses #{state.conversation.model} · no tools"}
           ],
           run: {{:reflect, :assessment}, "Ask model"}
         },
         %{
           label: "Opportunities",
           summary: "Record feedback",
           detail: [
             {:focus, "Find opportunities"},
             {:warning,
              "Ask the model to review this session and save qualifying suggestions as feedback records."},
             {:activity, "Uses #{state.conversation.model} · no tools"}
           ],
           run: {{:reflect, :opportunities}, "Ask and record"}
         }
       ]}
    end

    defp choices(state, {:review, "working"}) do
      {"Review", "Target",
       [
         review(state, "Working tree", "working", "Tracked changes against HEAD"),
         review(state, "Staged", "staged", "Only changes staged for commit"),
         revision("Commit", "commit", "HEAD", "One commit and its parent"),
         revision("Range", "range", "main..HEAD", "Between two revisions"),
         %{
           label: "Last report",
           summary: "Open stored findings",
           detail: [
             {:focus, "Last review report"},
             {:text, "Inspect the stored result for this session without calling the model."}
           ],
           run: {{:review, "report"}, "Open report"}
         },
         %{
           label: "End review",
           summary: "Leave read-only mode",
           detail: [
             {:focus, "End review"},
             {:text, "Return to the normal workflow and its tool permissions."}
           ],
           run: {{:review, "end"}, "End review"}
         }
       ]}
    end

    defp review(state, label, target, summary) do
      %{
        label: label,
        summary: summary,
        detail: [
          {:focus, label},
          {:text, summary},
          {:activity, "Ask the model · #{state.conversation.model}"},
          {:hint, "Read-only until /review end. Excludes untracked files. Limit 48,000 bytes."}
        ],
        run: {{:review, target}, "Ask model"}
      }
    end

    defp revision(label, target, example, summary) do
      %{
        label: label,
        summary: summary,
        detail: [
          {:focus, summary},
          {:answer, "/review #{target} #{example}"},
          {:text,
           "Edit the revision first. Submitting that line sends its diff to the model for read-only review."}
        ],
        fill: "/review #{target} "
      }
    end

    @doc "Confirm only in the same session. Effects checks the concrete destination and action again."
    @spec confirm(state :: TUI.t(), effect :: tuple()) :: TUI.t()
    def confirm(state, effect) do
      origin = state.modal.origin
      state = Modal.close(state)

      cond do
        {state.session, state.id} != origin or not is_nil(state.resume.down) ->
          Transcript.say(state, :lmx, "Session changed. Reopen the command to review it again.")

        state.conversation.busy? or is_map(state.history[:dispatch]) ->
          Transcript.say(state, :lmx, "Wait for this request to finish and reopen the command.")

        true ->
          {:noreply, started} = Effects.run(state, [effect])
          started
      end
    end
  end
end
