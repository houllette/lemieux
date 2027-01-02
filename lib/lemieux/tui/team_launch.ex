if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TeamLaunch do
    @moduledoc """
    Hands an ordinary chat over to a new lead only after a person reviews the brief.

    A team start is a separate session with its own recorded tool set. The
    original chat stays live until preparation succeeds. The worker cannot
    submit prompts. Only the screen still holding its launch token can make
    that first request, so cancelling a slow discovery cannot start a lead.
    """

    alias ExRatatui.Event.Key
    alias Lemieux.CLI.{Runtime, TeamPlan, Teams}
    alias Lemieux.Conversation
    alias Lemieux.Provider
    alias Lemieux.Session
    alias Lemieux.TUI
    alias Lemieux.TUI.{Choices, Editor, History, Lifecycle, Modal, Pastes, PromptDispatch}
    alias Lemieux.TUI.{TeamModelChoices, TeamSetup, Transcript}

    @doc false
    @spec ordinary?(state :: TUI.t()) :: boolean()
    def ordinary?(state), do: not Enum.any?(state.tool_choices.statuses, &(&1.name == "team"))

    @doc "Prefills the editor once, before typing can change or erase the proposed goal."
    @spec prefill(state :: TUI.t(), previous :: {String.t(), String.t()} | nil) :: TUI.t()
    def prefill(%{resume: %{team_request: {_, goal}}} = state, nil) when goal != "" do
      if Pastes.text(state) == "", do: Editor.replace(state.input, goal)
      state
    end

    def prefill(state, _previous), do: state

    @doc "Holds the initial goal until provider setup and repository trust have finished."
    @spec offer(state :: TUI.t()) :: TUI.t()
    def offer(%{resume: %{team_request: {mode, _}}, modal: nil} = state) do
      if History.held?(state.history) do
        state
      else
        open(put_in(state.resume.team_request, nil), mode, Pastes.text(state))
      end
    end

    def offer(state), do: state

    @doc false
    @spec open(state :: TUI.t(), mode :: String.t(), goal :: String.t()) :: TUI.t()
    def open(state, mode, goal) do
      cond do
        not ordinary?(state) ->
          Transcript.say(
            state,
            :lmx,
            "This session already has Teams. Use /new for a fresh start."
          )

        TeamSetup.available?(state, mode) ->
          TeamSetup.open(state, mode, goal)

        true ->
          Transcript.say(
            state,
            :lmx,
            "Team setup needs an idle coding session with planning and delegation enabled."
          )
      end
    end

    @doc "Starts a new, guarded session off the render loop. Keeps the form for retry."
    @spec start(state :: TUI.t(), spec :: map()) :: TUI.t()
    def start(%{session: session, modal: %{session: session}} = state, spec) do
      cond do
        not TeamSetup.available?(state, spec.mode) ->
          notice(state, "Wait for this session to become idle before starting a team.")

        state.history.queued != [] ->
          notice(state, "Send or remove queued prompts before switching sessions.")

        not allowed?(state, spec) ->
          notice(state, "Check both model choices, effort levels and planning permissions.")

        true ->
          launch(state, spec)
      end
    end

    def start(state, _spec), do: state

    defp allowed?(state, spec) do
      policy = Choices.command_policy(state)

      Conversation.command_decision(policy, {:plan, spec.goal}) == :allow and
        allowed_effort?(state, spec.lead, spec[:lead_effort]) and
        allowed_effort?(
          state,
          TeamModelChoices.effort_model(spec.member, spec.lead),
          spec[:member_effort]
        ) and
        Enum.all?([lead: spec.lead, model: spec.member], fn {target, value} ->
          state.catalog
          |> TeamModelChoices.matches(target, value, policy)
          |> Enum.any?(&(&1.value == value))
        end)
    end

    defp allowed_effort?(_state, _model, nil), do: true
    defp allowed_effort?(state, model, level), do: level in TeamModelChoices.efforts(state, model)

    defp launch(state, spec) do
      app = self()
      token = {state.session, make_ref()}
      resume = state.resume
      discovered = state.catalog.discovered

      :ok =
        Lifecycle.start_work(state, fn ->
          result = prepare(resume, app, spec, discovered)
          send(app, {:team_launch, token, result})
        end)

      state
      |> put_in([Access.key!(:resume), :busy?], true)
      |> put_in([Access.key!(:modal), :launching], token)
      |> notice("Preparing the lead session…  Esc cancel")
    end

    defp notice(state, text), do: put_in(state.modal.notice, text)

    defp prepare(resume, app, spec, discovered) do
      with {:ok, session} <- attempt(fn -> resume.team_setup.start.(app, spec) end) do
        result = attempt(fn -> prepare_lead(session, resume, spec, discovered) end)
        unless match?({:ok, _, _, _, _}, result), do: Runtime.stop_session(session)
        result
      end
    end

    # Host and provider callbacks can fail before or after the candidate
    # exists. Always return an answer and stop a rejected session first.
    defp attempt(work) do
      work.()
    rescue
      error -> {:error, Exception.message(error)}
    catch
      _kind, reason -> {:error, reason}
    end

    defp prepare_lead(session, resume, spec, discovered) do
      # Startup connections can outlast a normal session call. Wait here,
      # on the worker, for the same effective catalog the lead will use.
      Session.mcp_status(session, :infinity)
      context = Session.delegation_context(session)

      # A rejected candidate still has a transcript. Record the approval
      # requirement before either model check, even on a later resume by ID.
      with {:ok, prompt} <- TeamPlan.begin(session, spec),
           true <- context.model == spec.lead,
           :ok <- Provider.validate_model(context.provider, spec.lead, Session.catalog(session)),
           :ok <- lead_effort(session, spec[:lead_effort]),
           :ok <- Teams.select_model(session, spec.member, discovered),
           {details, sessions} = Lifecycle.team_details(session, resume),
           true <- spec[:member_effort] == get_in(details, [:team_models, :member_effort]) do
        {:ok, details, sessions, spec.goal, prompt}
      else
        false -> {:error, :model_unavailable}
        error -> error
      end
    end

    defp lead_effort(_session, nil), do: :ok

    defp lead_effort(session, level) do
      with {:ok, ^level} <- Session.set_reasoning_effort(session, level), do: :ok
    end

    @doc false
    @spec waiting(event :: term(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def waiting(%Key{code: "esc"}, state),
      do: {:noreply, Modal.close(put_in(state.resume.busy?, false))}

    def waiting(_event, state), do: {:noreply, state}

    @doc false
    @spec answer(state :: TUI.t(), token :: tuple(), result :: tuple()) :: {:noreply, TUI.t()}
    def answer(
          %{session: session, modal: %{launching: token}} = state,
          {session, _} = token,
          result
        ),
        do: ready(state, result)

    def answer(state, _token, {:ok, details, _, _, _}) do
      Lifecycle.start_work(state, fn -> Runtime.stop_session(details.session) end)
      {:noreply, state}
    end

    def answer(state, _token, _result), do: {:noreply, state}

    defp ready(state, {:ok, details, sessions, goal, prompt}) do
      :ok = Editor.replace(state.input, "")

      state =
        state
        |> Pastes.clear()
        |> Modal.close()
        |> Lifecycle.switched(details, sessions, nil)
        |> Transcript.say(:you, goal)
        |> submit(prompt, "Drafting a read-only plan · review it before teammates start")

      {:noreply, state}
    end

    defp ready(state, {:error, reason}) do
      state = put_in(state.resume.busy?, false)
      state = update_in(state.modal, &Map.delete(&1, :launching))
      {:noreply, notice(state, "Could not start the lead · " <> Lifecycle.describe(reason))}
    end

    @doc "Dispatches the host-generated instructions literally, without expanding references."
    @spec submit(state :: TUI.t(), prompt :: String.t(), note :: String.t()) :: TUI.t()
    def submit(state, prompt, note) do
      state
      |> Transcript.say(:lmx, note)
      |> PromptDispatch.start(prompt, [literal: true, authored_ranges: []], nil)
    end
  end
end
