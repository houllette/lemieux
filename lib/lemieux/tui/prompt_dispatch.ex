if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.PromptDispatch do
    @moduledoc """
    Tracks one prompt from host preparation to session acknowledgement.

    A staged prompt keeps its queue position and attached notes until the
    session accepts it. Its acknowledgement goes to the screen that
    subscribes to the session, preserving order with the turn's events.
    """

    alias Lemieux.Conversation
    alias Lemieux.Session
    alias Lemieux.TUI
    alias Lemieux.TUI.CommandResult
    alias Lemieux.TUI.History
    alias Lemieux.TUI.Transcript
    alias Lemieux.TUI.Turn

    @type t :: %{
            session: pid(),
            queued?: boolean(),
            notes: [String.t()],
            waiting:
              {:workflow | :prepare, Task.t()} | {:reply | :retry, :gen_server.request_id()}
          }

    @doc "Reserves dispatch for a workflow command until it returns its prompt or status."
    @spec workflow(state :: TUI.t(), work :: (-> term())) :: TUI.t()
    def workflow(state, work) do
      task =
        async(state, fn ->
          try do
            work.()
          catch
            :exit, _reason -> {:said, "The session did not answer the workflow command."}
          end
        end)

      dispatch = %{session: state.session, queued?: false, notes: [], waiting: {:workflow, task}}
      put_in(state.history[:dispatch], dispatch)
    end

    defp async(%{resume: %{task_supervisor: nil}}, work), do: Task.async(work)
    defp async(state, work), do: Task.Supervisor.async_nolink(state.resume.task_supervisor, work)

    @doc "Wait for retry admission before letting a queued command or prompt pass it."
    @spec retry(state :: TUI.t()) :: TUI.t()
    def retry(%{session: nil} = state),
      do: CommandResult.put(state, "/retry", "No session is running", tone: :warning)

    def retry(state) do
      request = Session.prompt_request(state.session, :retry, [])
      dispatch = %{session: state.session, queued?: false, notes: [], waiting: {:retry, request}}
      put_in(state.history[:dispatch], dispatch)
    end

    @doc "Starts prompt dispatch with any consumed context notes."
    @spec start(
            state :: TUI.t(),
            text :: String.t(),
            opts :: keyword(),
            notes_meta ::
              {:queued, [String.t()]} | {:direct, [String.t()]} | [String.t()] | nil
          ) :: TUI.t()
    def start(state, text, opts, notes_meta) do
      session = state.session

      {queued?, notes} =
        case notes_meta do
          {:queued, notes} -> {true, notes}
          {:direct, notes} -> {false, notes}
          notes when is_list(notes) -> {true, notes}
          nil -> {false, []}
        end

      dispatch = %{session: session, queued?: queued?, notes: notes}

      case state.references.before_prompt do
        nil ->
          finish(state, dispatch, submit(session, text, opts))

        prepare ->
          work = fn -> prepare(prepare, session, text, opts) end

          task = async(state, work)
          put_in(state.history[:dispatch], Map.put(dispatch, :waiting, {:prepare, task}))
      end
    end

    defp submit(session, text, opts) do
      Session.prompt(session, text, opts)
    catch
      :exit, _gone -> {:error, :not_running}
    end

    # A host callback can exit (for example, a configuration watcher went
    # away). Report that at this boundary without losing the queued input.
    defp prepare(callback, session, text, opts) do
      case callback.(session) do
        :ok -> {:ok, text, opts}
        {:error, reason} -> {:error, reason}
        _other -> {:error, "prompt preparation failed"}
      end
    catch
      _kind, _reason -> {:error, "prompt preparation failed"}
    end

    @doc "Settle a prompt or return the retry result for the shared command dispatcher."
    @spec receive_reply(state :: TUI.t(), message :: term()) :: TUI.t() | {:retry_result, term()}
    def receive_reply(%{history: %{dispatch: %{waiting: {:workflow, _}}}} = state, _message),
      do: state

    def receive_reply(
          %{history: %{dispatch: %{waiting: {:prepare, task}} = dispatch}} = state,
          message
        ),
        do: prepared(state, dispatch, task.ref, message)

    def receive_reply(
          %{history: %{dispatch: %{waiting: {kind, request}} = dispatch}} = state,
          message
        )
        when kind in [:reply, :retry] do
      case :gen_server.check_response(message, request) do
        {:reply, result} -> received(state, dispatch, result)
        {:error, _gone} -> received(state, dispatch, {:error, :not_running})
        :no_reply -> state
      end
    end

    defp received(_, %{waiting: {:retry, _}}, result), do: {:retry_result, result}
    defp received(state, dispatch, result), do: finish(state, dispatch, result)

    @doc "Cancels the pending prompt dispatch."
    @spec cancel(state :: TUI.t()) :: TUI.t()
    def cancel(%{history: %{dispatch: %{waiting: {:retry, request}}}} = state) do
      :gen_server.receive_response(request, 0)
      %{state | history: Map.delete(state.history, :dispatch)}
    end

    def cancel(%{history: %{dispatch: %{waiting: waiting} = dispatch}} = state) do
      case waiting do
        {kind, task} when kind in [:workflow, :prepare] -> Task.shutdown(task, :brutal_kill)
        {:reply, request} -> :gen_server.receive_response(request, 0)
      end

      finish(state, dispatch, {:error, :cancelled})
    end

    def cancel(state), do: state

    defp prepared(state, dispatch, ref, {ref, result}) do
      Process.demonitor(ref, [:flush])

      # Have the session reply to the subscriber directly. A worker forwarding
      # :busy can be overtaken by :finished, stranding the queue. A forwarded
      # :ok can even arrive after the answer that should follow its echo.
      case result do
        {:ok, text, opts} ->
          request = Session.prompt_request(dispatch.session, text, opts)
          put_in(state.history.dispatch.waiting, {:reply, request})

        {:error, _reason} = error ->
          finish(state, dispatch, error)
      end
    end

    defp prepared(state, dispatch, ref, {:DOWN, ref, :process, _pid, _reason}),
      do: finish(state, dispatch, {:error, "prompt preparation stopped"})

    defp prepared(state, _dispatch, _ref, _message), do: state

    defp finish(state, dispatch, result) do
      state = %{state | history: Map.delete(state.history, :dispatch)}
      settle(state, dispatch, result)
    end

    defp settle(state, %{queued?: true}, :ok) do
      [typed | _rest] = state.history.queued
      history = state.history |> History.advance() |> History.record(typed)
      state = %{state | history: history}
      state |> Transcript.say(:you, typed) |> Turn.started()
    end

    defp settle(state, _dispatch, :ok), do: Turn.started(state)

    defp settle(state, dispatch, {:error, reason}) do
      conversation = %{
        state.conversation
        | busy?: not is_nil(state.turn.started_at),
          pending_context: dispatch.notes ++ state.conversation.pending_context
      }

      state = %{state | conversation: conversation}

      cond do
        dispatch.queued? and reason == :busy ->
          state

        dispatch.queued? ->
          Transcript.say(
            put_in(state.history[:queue_failed?], true),
            :lmx,
            "could not send queued #1: #{describe(reason)} · Enter on an empty line retries it"
          )

        true ->
          Transcript.say(state, :lmx, "could not send prompt: #{describe(reason)}")
      end
    end

    defp describe({:hook_denied, reason}), do: Conversation.describe(reason)
    defp describe(reason), do: Conversation.describe(reason)
  end
end
