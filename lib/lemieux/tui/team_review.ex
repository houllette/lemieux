if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TeamReview do
    @moduledoc """
    Reviews the lead's saved assignments after a planning turn or resume.

    The screen holds a copy for scrolling. Approval names that exact revision
    and checks it in the durable workflow. Closing the panel leaves the lead
    read-only. F5 brings it back without sending anything to a model.
    """

    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias Lemieux.CLI.TeamPlan
    alias Lemieux.Conversation
    alias Lemieux.Session
    alias Lemieux.TUI

    alias Lemieux.TUI.{
      Choices,
      Composer,
      Editor,
      History,
      Lifecycle,
      Modal,
      Screen,
      TeamLaunch,
      Transcript
    }

    alias Lemieux.TUI.TeamReview.View

    @typep reply :: {:noreply, TUI.t()}

    @doc "Loads a draft from the session, outside the render loop."
    @spec snapshot(session :: pid(), entries :: list()) :: map() | nil
    def snapshot(session, entries) do
      case TeamPlan.review(session) do
        {:ok, review} ->
          note = latest_note(entries)
          Map.merge(review, %{note: note, interrupted?: is_nil(note) and review.summary != ""})

        _ ->
          nil
      end
    end

    # A planner can describe assumptions and risks in its answer. Restrict
    # that preview to the current exchange's finished public text. An old
    # answer, a partial message or a tool call is not a new recommendation.
    defp latest_note(entries) do
      last = entries |> Enum.reverse() |> Enum.find(&(&1.type in [:user, :assistant]))

      with %{type: :assistant, payload: payload} <- last,
           true <- payload["partial"] != true and payload["tool_calls"] in [nil, []],
           {:ok, text} <- Lemieux.Transcript.latest_assistant_text([last]) do
        text
      else
        _ -> nil
      end
    end

    @doc false
    @spec observe(state :: TUI.t(), workflow :: map()) :: TUI.t()
    def observe(state, %{"phase" => "planning", "required_plan" => %{"kind" => "team"}}),
      do: put_in(state.session_view.team_review, %{})

    def observe(state, _workflow), do: put_in(state.session_view.team_review, nil)

    @doc "Refreshes only after a planning turn finishes, never on a partial todo update."
    @spec refresh(state :: TUI.t(), outcome :: :complete | :interrupted) :: TUI.t()
    def refresh(state, outcome \\ :complete)

    def refresh(%{session_view: %{team_review: %{}}, session: session} = state, outcome)
        when is_pid(session) do
      token = make_ref()

      work(state, fn ->
        {:draft, token, outcome, snapshot(session, Session.snapshot(session).entries)}
      end)

      put_in(state.session_view.team_review, %{pending: token})
    end

    def refresh(state, _outcome), do: state

    @doc false
    @spec restore(state :: TUI.t()) :: TUI.t()
    def restore(%{modal: nil, session_view: %{team_review: %{spec: _}}} = state) do
      # Never turn keystrokes from an in-progress chat draft into review
      # shortcuts. An explicit F5 opens the panel and preserves that input.
      if Composer.typed_value(state) == "",
        do: open(state),
        else: Transcript.say(state, :lmx, "Team plan ready · F5 to review")
    end

    def restore(state), do: state

    @doc false
    @spec open(state :: TUI.t()) :: TUI.t()
    def open(%{modal: nil, session_view: %{team_review: %{spec: _} = review}} = state) do
      if idle?(state) do
        modal = %{
          kind: :team_review,
          session: state.session,
          review: review,
          stage: :review,
          offset: 0,
          notice: nil,
          editor: ExRatatui.textarea_new()
        }

        %{state | modal: modal}
      else
        state
      end
    end

    def open(state), do: state

    defp idle?(state) do
      not state.conversation.busy? and not state.resume.busy? and is_nil(state.resume.down) and
        is_nil(state.tools.question_flow) and is_nil(state.tools.mcp_flow) and
        not History.held?(state.history) and state.history.queued == [] and
        is_nil(state.history[:dispatch])
    end

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: reply()
    def key(event, state), do: {:noreply, handle_key(event, state)}

    defp handle_key(_, %{modal: %{stage: :saving}} = state), do: state
    defp handle_key(%Key{code: "esc"}, state), do: action(state, :close)
    defp handle_key(%Key{code: "c", modifiers: ["ctrl"]}, state), do: action(state, :close)

    defp handle_key(%Key{code: "enter", kind: "press", modifiers: []}, state),
      do: action(state, :submit)

    defp handle_key(%Key{code: "enter", modifiers: ["shift"]}, state), do: insert(state, "\n")
    defp handle_key(%Key{code: "enter"}, state), do: state

    defp handle_key(%Key{code: code, modifiers: mods}, %{modal: %{stage: :revise}} = state) do
      :ok = ExRatatui.textarea_handle_key(state.modal.editor, code, mods)
      put_in(state.modal.notice, nil)
    end

    defp handle_key(%Key{code: "a", modifiers: [], kind: "press"}, state),
      do: action(state, :approve)

    defp handle_key(%Key{code: "r", modifiers: [], kind: "press"}, state),
      do: action(state, :revise)

    defp handle_key(%Key{kind: "press", code: code}, %{modal: %{stage: :confirm}} = state)
         when byte_size(code) == 1,
         do: stage(state, :review)

    defp handle_key(%Key{code: code}, state) do
      case code do
        "up" -> move(state, -1)
        "down" -> move(state, 1)
        "page_up" -> move(state, -View.page(state))
        "page_down" -> move(state, View.page(state))
        "home" -> put_in(state.modal.offset, 0)
        "end" -> put_in(state.modal.offset, View.last(state))
        _ -> state
      end
    end

    @doc false
    @spec paste(event :: Paste.t(), state :: TUI.t()) :: reply()
    def paste(%Paste{content: text}, state),
      do: {:noreply, insert(state, String.replace(text, ~r/\r\n?/, "\n"))}

    defp insert(%{modal: %{stage: :revise}} = state, text) do
      :ok = ExRatatui.textarea_insert_str(state.modal.editor, text)
      put_in(state.modal.notice, nil)
    end

    defp insert(state, _), do: state

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: reply()
    def mouse(_event, %{modal: %{stage: :saving}} = state), do: {:noreply, state}
    def mouse(%Mouse{kind: "scroll_up"}, state), do: {:noreply, move(state, -3)}
    def mouse(%Mouse{kind: "scroll_down"}, state), do: {:noreply, move(state, 3)}

    def mouse(%Mouse{kind: "down", button: "left"} = event, state),
      do: {:noreply, action(state, View.hit(state, event))}

    def mouse(_, state), do: {:noreply, state}

    defp move(state, by),
      do: put_in(state.modal.offset, min(max(state.modal.offset + by, 0), View.last(state)))

    defp action(%{modal: %{stage: :review}} = state, :close),
      do:
        state
        |> Modal.close()
        |> Transcript.say(:lmx, "Planning paused · F5 review · /new leaves the team session")

    defp action(state, :close), do: stage(state, :review)
    defp action(state, :revise), do: stage(state, :revise)
    defp action(%{modal: %{review: %{summary: ""}}} = state, :approve), do: state
    defp action(state, :approve), do: stage(state, :confirm)

    defp action(%{modal: %{stage: :confirm, review: review}} = state, :submit),
      do:
        request(state, "approve", fn session ->
          TeamPlan.approve(session, review.revision, review.spec.mode)
        end)

    defp action(%{modal: %{stage: :revise}} = state, :submit) do
      feedback = state.modal.editor |> ExRatatui.textarea_get_value() |> String.trim()

      cond do
        feedback == "" ->
          put_in(state.modal.notice, "Tell the lead what to change.")

        byte_size(feedback) > TeamPlan.limit(:feedback) ->
          put_in(state.modal.notice, "Feedback exceeds #{TeamPlan.limit(:feedback)} bytes.")

        true ->
          request(state, "edit " <> feedback, fn session -> TeamPlan.revise(session, feedback) end)
      end
    end

    defp action(state, {:editor, rect, x, y}) do
      Editor.place_cursor(state.modal.editor, rect.width, rect.height, x, y)
      state
    end

    defp action(state, _), do: state

    defp stage(state, stage),
      do: put_in(state.modal, %{state.modal | stage: stage, notice: nil})

    defp request(state, command, callback) do
      session = state.session
      policy = Choices.command_policy(state)
      phase = state.modal.stage

      with true <-
             idle?(state) and state.modal.session == session and View.usable?(Screen.panes(state)),
           :allow <- Conversation.command_decision(policy, {:plan, command}) do
        work(state, fn -> {:decision, phase, callback.(session)} end)
        stage(state, :saving)
      else
        false ->
          put_in(
            state.modal.notice,
            "Check the terminal size and wait for the session to be idle."
          )

        {:deny, message} ->
          put_in(state.modal.notice, message)
      end
    end

    defp work(state, callback) do
      app = self()
      session = state.session

      Lifecycle.start_work(state, fn ->
        result =
          try do
            callback.()
          catch
            :exit, reason -> {:error, reason}
          end

        send(app, {:team_review, session, result})
      end)
    end

    @doc false
    @spec answer(state :: TUI.t(), session :: pid(), result :: term()) :: reply()
    def answer(%{session: session} = state, session, :open), do: {:noreply, refresh(state)}
    def answer(%{session: session} = state, session, :restore), do: {:noreply, restore(state)}

    def answer(%{session: session} = state, session, {:revision_prompt, prompt}) do
      if idle?(state) and is_nil(state.modal),
        do: {:noreply, TeamLaunch.submit(state, prompt, "Revising team plan")},
        else: {:noreply, Transcript.say(state, :lmx, "Busy · retry /plan edit when idle")}
    end

    def answer(
          %{session: session, session_view: %{team_review: %{pending: token}}} = state,
          session,
          {:draft, token, :interrupted, %{} = review}
        ) do
      state = put_in(state.session_view.team_review, Map.put(review, :interrupted?, true))

      {:noreply,
       Transcript.say(state, :lmx, "Planning interrupted · F5 to inspect the saved draft")}
    end

    def answer(
          %{session: session, session_view: %{team_review: %{pending: token}}} = state,
          session,
          {:draft, token, _outcome, review}
        ) do
      state = put_in(state.session_view.team_review, review)
      {:noreply, restore(state)}
    end

    def answer(
          %{session: session, modal: %{kind: :team_review, session: session, stage: :saving}} =
            state,
          session,
          {:decision, phase, {:ok, prompt}}
        ) do
      note =
        if phase == :confirm,
          do: "Plan approved · handing execution to the lead",
          else: "Changes requested · waiting for a revised plan"

      {:noreply, state |> Modal.close() |> TeamLaunch.submit(prompt, note)}
    end

    def answer(
          %{session: session, modal: %{kind: :team_review, session: session, stage: :saving}} =
            state,
          session,
          {:decision, :confirm, {:error, reason}}
        )
        when reason in [:stale_team_mode, :stale_plan] do
      {:noreply,
       state
       |> Modal.close()
       |> Transcript.say(:lmx, "The plan or team mode changed · review again")
       |> refresh()}
    end

    def answer(%{session: session} = state, session, {:decision, _, {:error, reason}}),
      do: answer(state, session, {:error, reason})

    def answer(
          %{session: session, modal: %{kind: :team_review}} = state,
          session,
          {:error, reason}
        ) do
      state = stage(state, :review)

      {:noreply,
       put_in(state.modal.notice, "Plan not submitted · " <> Lifecycle.describe(reason))}
    end

    def answer(state, _, _), do: {:noreply, state}

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    defdelegate render(state, panes), to: View
  end
end
