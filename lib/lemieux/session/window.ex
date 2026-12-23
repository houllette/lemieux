defmodule Lemieux.Session.Window do
  @moduledoc false

  # The window a session plans compaction against, and what it tells the
  # person about it.
  #
  # Three things can say how big a model's window is, trusted in a known
  # order. A host's `:context_window` is an instruction. A provider's catalog,
  # or a refusal that states the window, is knowledge about the model. What
  # the serving endpoint reports giving the model (`{:context_window, tokens}`
  # after an answer — a local Ollama daemon, today) is knowledge about this
  # server, and the only one of the three a local model has: such a server
  # sizes the window when it loads the model and drops what does not fit
  # instead of refusing it. So a served window replaces anything discovered
  # and bounds even a configured one. Planning against 32,768 tokens while
  # the server keeps 4,096 is how a session loses the task it was given with
  # nobody saying so: measured, the person's request and the file the model
  # had just read were gone from the third request, and the run ended with an
  # empty answer and exit 0.
  #
  # The notices are said when a request is about to be planned rather than
  # when the session starts. Said at start they reached nobody: the TUI
  # starts its session before it knows the session's id and drops what
  # arrives before then, and `lmx run` subscribes when it sends the prompt.
  # A recorded TUI run showed the accurate "planning as if it held 128k
  # tokens" note zero times. Before the first request every host that will
  # ever listen is listening, and the request is what the notice is about.

  alias Lemieux.Clock
  alias Lemieux.Context.Forecast
  alias Lemieux.Provider
  alias Lemieux.Request
  alias Lemieux.Session.Compacting
  alias Lemieux.Session.Core
  alias Lemieux.Session.Requests
  alias Lemieux.Session.Setup
  alias Lemieux.Session.State
  alias Lemieux.Supervisor, as: Sup

  # Some routes ask a daemon over HTTP. Let the person keep choosing a model
  # and effort during that round trip. Only the latest task's reference can
  # settle a lookup, even if the person switches away and back to the same model.
  @lookup_timeout_ms 5_000

  @doc "Publishes a configured window or starts a fresh provider lookup."
  @spec refresh(state :: State.t()) :: State.t()
  def refresh(%{context_window_source: :configured} = state),
    do: publish(%{state | served_window: nil})

  def refresh(%{provider: provider, model: model} = state) do
    cancel_lookup(state)

    # The session traps exits. Link the worker so a killed session cannot
    # strand a daemon request after its timeout owner disappears.
    task =
      Task.Supervisor.async(Sup.task_supervisor(state.supervisor), fn ->
        Provider.context_window(provider, model)
      end)

    timer = Clock.send_after(state.clock, self(), {:window_timeout, task.ref}, @lookup_timeout_ms)

    %{
      state
      | context_window: nil,
        context_window_source: :provider,
        served_window: nil,
        window_lookup: %{task: task, timer: timer, waiting?: false}
    }
  end

  @doc "Stops the active lookup task and its deadline timer."
  @spec cancel_lookup(state :: State.t()) :: :ok
  def cancel_lookup(%{window_lookup: nil}), do: :ok

  def cancel_lookup(%{window_lookup: lookup} = state) do
    Clock.cancel(state.clock, lookup.timer)
    Task.shutdown(lookup.task, :brutal_kill)
    :ok
  end

  @doc "Releases the waiting turn while allowing the window lookup to finish."
  @spec cancel_wait(state :: State.t()) :: State.t()
  def cancel_wait(%{window_lookup: nil} = state), do: state
  def cancel_wait(state), do: put_in(state.window_lookup.waiting?, false)

  @doc "Publishes the lookup result and starts a waiting turn when needed."
  @spec resolved(state :: State.t(), window :: pos_integer() | nil) :: State.t()
  def resolved(%{window_lookup: lookup} = state, window) do
    Clock.cancel(state.clock, lookup.timer)
    window = if is_integer(window) and window > 0, do: window
    state = publish(%{state | window_lookup: nil, context_window: window})
    if lookup.waiting?, do: Requests.start_turn(state), else: state
  end

  defp publish(state) do
    state = Setup.notice_unknown_window(state)
    Core.emit(state, {:context, Compacting.context(state)})
  end

  # What a session needs beyond its own instructions and tools to do any
  # work: the prompt, a file or two and the answers. lmx's instructions and
  # nine tools come to about 3,500 tokens, so Ollama's smallest default
  # window (4,096) leaves under 600 for all of that.
  @working_room 8_192

  # Before a request is planned: the unknown-window note once per model, and
  # whether the known window leaves room to work, once per model and window.
  @doc "Reports an unknown or unusually small context window when appropriate."
  @spec notice(state :: State.t()) :: State.t()
  def notice(state), do: state |> Setup.notice_unknown_window() |> notice_small()

  # The provider said what window the server gave the model. Unchanged news is
  # no news; a new window is a new chance for compaction, so a backoff earned
  # against the old one is forgotten, as it is when the model changes.
  @doc "Records the window actually served for the current model."
  @spec learn_served(state :: State.t(), window :: pos_integer()) :: State.t()
  def learn_served(%{served_window: window} = state, window), do: state

  def learn_served(state, window) do
    state
    |> served(window)
    |> Core.forget_compaction_failures()
    |> notice_small()
  end

  defp served(%{context_window_source: :configured} = state, window),
    do: %{state | served_window: window}

  defp served(state, window),
    do: %{state | served_window: window, context_window: window, context_window_source: :served}

  # The model's real window as far as anything has said: the smaller of what
  # the session was told and what the server reported serving, or nil.
  @doc "Returns the known window using the provider and observed serving limits."
  @spec known(state :: State.t()) :: pos_integer() | nil
  def known(%{context_window: nil, served_window: served}), do: served
  def known(%{context_window: window, served_window: nil}), do: window
  def known(%{context_window: window, served_window: served}), do: min(window, served)

  # The window the trigger and the retained tail are sized against: the known
  # one, or the fallback when nothing is known, and never more than the cap.
  @doc "Applies the compaction cap to the known or fallback planning window."
  @spec planning(state :: State.t()) :: pos_integer() | nil
  def planning(state) do
    case known(state) || state.context_window_fallback do
      nil -> nil
      window -> capped(window, state.compaction.window_cap)
    end
  end

  defp capped(window, cap) when is_integer(cap), do: min(window, cap)
  defp capped(window, _uncapped), do: window

  # What every request of this session costs before any conversation: its
  # own instructions and its tools, the part no compaction can cut, at the
  # estimate the threshold forecasts with. Not a prepared request's: a
  # `prepare_next_turn` hook may add to the system prompt in proportion to
  # the conversation, and a summary that cut the conversation also cuts that.
  @doc "Estimates the tokens consumed by the system prompt and tool catalog."
  @spec overhead(state :: State.t()) :: non_neg_integer()
  def overhead(state) do
    %Request{model: state.model, system: state.system, tools: state.tools}
    |> Forecast.input([], counter: state.compaction.input_token_counter)
    |> Map.fetch!(:input_tokens)
  end

  defp notice_small(state) do
    case known(state) do
      nil -> state
      window -> weigh(state, window)
    end
  end

  defp weigh(%{window_checked: {model, window}, model: model} = state, window), do: state

  defp weigh(state, window) do
    state = %{state | window_checked: {state.model, window}}
    overhead = overhead(state)

    if window < overhead + @working_room do
      Core.emit(
        state,
        {:context_window_small,
         %{model: state.model, window: window, overhead: overhead, source: source(state, window)}}
      )
    else
      state
    end
  end

  defp source(%{served_window: window}, window), do: :served
  defp source(state, _window), do: state.context_window_source
end
