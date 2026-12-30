defmodule Lemieux.Session.TimeLimit do
  @moduledoc false

  alias Lemieux.Clock
  alias Lemieux.Session.Core
  alias Lemieux.Session.Prompts
  alias Lemieux.Session.Questions
  alias Lemieux.Session.State

  # The host saves a UTC instant so time offline counts. Once mounted, use
  # elapsed time. Neither a stream event nor a wall-clock correction can
  # buy another turn. A long allowance may need more than one OTP timer.
  @max_timer 4_294_967_295

  @doc "Arms the host's absolute cutoff, independently of advisory budget notices."
  @spec arm(state :: State.t(), cutoff :: integer() | nil) :: State.t()
  def arm(state, nil), do: state

  def arm(state, cutoff) when is_integer(cutoff) do
    now = Clock.now_ms(state.clock)
    left = max(0, cutoff - Clock.utc_ms(state.clock))
    at = now + left

    state =
      if is_nil(state.deadline_at) or at < state.deadline_at do
        %{state | deadline_ms: max(left, 1), deadline_at: at}
      else
        state
      end

    schedule(%{state | time_limit_at_ms: cutoff}, at, left)
  end

  def arm(_state, _cutoff),
    do: raise(ArgumentError, ":time_limit_at_ms must be Unix milliseconds")

  defp schedule(state, _at, 0), do: %{state | time_limit: :expired}

  defp schedule(state, at, left) do
    ref = make_ref()
    timer = Clock.send_after(state.clock, self(), {:time_limit, ref}, min(left, @max_timer))
    %{state | time_limit: %{at: at, ref: ref, timer: timer}}
  end

  @doc "Handles a timer belonging to this session, including a long timer's next chunk."
  @spec elapsed(state :: State.t(), ref :: reference()) :: State.t()
  def elapsed(%{time_limit: %{ref: ref, at: at}} = state, ref) do
    case at - Clock.now_ms(state.clock) do
      left when left > 0 -> schedule(state, at, left)
      _ -> expire(state)
    end
  end

  def elapsed(state, _ref), do: state

  @doc "Closes the race between reaching the cutoff and receiving its timer."
  @spec enforce(state :: State.t()) :: State.t()
  def enforce(%{time_limit: %{at: at}} = state) do
    if Clock.now_ms(state.clock) >= at do
      disarm(state)
      expire(state)
    else
      state
    end
  end

  def enforce(state), do: state

  defp expire(state) do
    state = %{state | time_limit: :expired}

    if Core.busy?(state),
      do: Prompts.do_cancel(state, :deadline_exceeded, :deadline_exceeded),
      else: Questions.cancel(state)
  end

  @doc "Releases the outstanding timer when a session stops early."
  @spec disarm(state :: State.t()) :: :ok
  def disarm(%{time_limit: %{timer: timer}} = state), do: Clock.cancel(state.clock, timer)
  def disarm(_state), do: :ok
end
