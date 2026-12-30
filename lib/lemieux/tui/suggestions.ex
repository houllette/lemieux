if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Suggestions do
    @moduledoc """
    One optional hint between turns. Only the screen owns the editor. The
    worker gets the session, model and answer id, never the draft. The token
    changes even if somebody types and then erases the entire draft before
    the worker replies.
    """

    alias Lemieux.TUI
    alias Lemieux.TUI.Lifecycle

    @type callback :: (pid(), String.t(), String.t() -> String.t() | nil)
    @type t :: %{
            session: pid(),
            model: String.t(),
            answer: String.t(),
            token: reference(),
            phase: :candidate | :waiting | :running | :ready,
            text: String.t() | nil
          }

    @doc false
    @spec clear(state :: TUI.t()) :: TUI.t()
    def clear(state), do: put_in(state.session_view.suggestion, nil)

    @doc false
    @spec answer(state :: TUI.t(), id :: String.t(), payload :: map()) :: TUI.t()
    def answer(state, id, payload) do
      if state.status.suggest_prompt && payload["partial"] != true &&
           payload["tool_calls"] in [nil, []] do
        put_in(state.session_view.suggestion, %{
          session: state.session,
          model: state.conversation.model,
          answer: id,
          token: make_ref(),
          phase: :candidate,
          text: nil
        })
      else
        clear(state)
      end
    end

    @doc false
    @spec after_turn(state :: TUI.t(), reason :: term()) :: TUI.t()
    def after_turn(%{session_view: %{suggestion: %{phase: :candidate} = hint}} = state, reason)
        when reason in [:ok, :stop] do
      if current?(state, hint) do
        Process.send_after(self(), {:suggest_prompt, hint.token}, 300)
        put_in(state.session_view.suggestion.phase, :waiting)
      else
        clear(state)
      end
    end

    def after_turn(state, _reason), do: clear(state)

    @doc false
    @spec request(state :: TUI.t(), token :: reference()) :: TUI.t()
    def request(
          %{session_view: %{suggestion: %{phase: :waiting, token: token} = hint}} = state,
          token
        ) do
      if current?(state, hint) do
        app = self()
        callback = state.status.suggest_prompt

        Lifecycle.start_work(state, fn ->
          send(app, {:prompt_suggestion, token, suggest(callback, hint)})
        end)

        put_in(state.session_view.suggestion.phase, :running)
      else
        clear(state)
      end
    end

    def request(state, _token), do: state

    defp suggest(callback, hint) do
      callback.(hint.session, hint.model, hint.answer)
    catch
      # A host callback may fail or the session may have gone away.
      _kind, _reason -> nil
    end

    @doc false
    @spec arrive(state :: TUI.t(), token :: reference(), text :: String.t() | nil) :: TUI.t()
    def arrive(
          %{session_view: %{suggestion: %{phase: :running, token: token} = hint}} = state,
          token,
          text
        ) do
      if is_binary(text) and current?(state, hint),
        do: put_in(state.session_view.suggestion, %{hint | phase: :ready, text: text}),
        else: clear(state)
    end

    def arrive(state, _token, _text), do: state

    @doc false
    @spec offered(state :: TUI.t()) :: String.t() | nil
    def offered(%{session_view: %{suggestion: %{phase: :ready} = hint}} = state) do
      if current?(state, hint), do: hint.text
    end

    def offered(_state), do: nil

    defp current?(
           %{
             session: session,
             conversation: %{model: model, busy?: false, approvals: [], asking: nil},
             turn: %{started_at: nil},
             resume: %{down: nil, busy?: false},
             modal: nil,
             overlay: nil,
             tools: %{question_flow: nil, mcp_flow: nil},
             history: %{queued: []} = history,
             input: input
           },
           %{session: session, model: model}
         ) do
      is_nil(history[:dispatch]) and ExRatatui.textarea_get_value(input) == ""
    end

    defp current?(_state, _hint), do: false
  end
end
