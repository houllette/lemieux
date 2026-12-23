defmodule Lemieux.Session.CycleReview do
  @moduledoc false

  alias Lemieux.JobBudget
  alias Lemieux.Progress
  alias Lemieux.Session.Compacting
  alias Lemieux.Session.Core
  alias Lemieux.Session.Document
  alias Lemieux.Session.DocumentRequest
  alias Lemieux.Session.ToolWave
  alias Lemieux.Tool

  @namespace "lemieux.progress_guard"
  @timeout_ms 10_000
  @max_estimated_cost_usd 0.10
  @extra_turns 3

  # One check per prompt. The grace period only defers the window rule.
  # A stuck wave, exhausted budget or host policy can still stop any request.
  @doc "Checks the recent tool cycle and records the result of a requested review."
  @spec check(state :: map(), message :: String.t()) :: map()
  def check(%{wave: %{review_until: until}} = state, message) when is_integer(until) do
    if state.turns_taken < until,
      do: Compacting.continue(state),
      else: stop(state, message, "limit", "The repeated calls continued after review.")
  end

  def check(state, message) do
    if room?(state) do
      review(state, message)
    else
      stop(state, message, "unavailable", "No room for a review and a continuation.")
    end
  end

  defp room?(state) do
    state.turns_taken + 2 <= state.max_turns and
      (is_nil(state.max_requests) or state.request_count + 2 <= state.max_requests) and
      JobBudget.check(state.job_budget, 0, 2) == :ok
  end

  defp review(state, message) do
    trigger = trigger(state)
    calls = state.wave.recent_calls
    request = Progress.cycle_request(state.model, objective(state), calls, trigger["repeated"])
    until = min(state.turns_taken + 1 + @extra_turns, state.max_turns)
    build = fn result -> decision(trigger, result, until) end
    resume = fn state, reply -> resume(state, reply, message) end

    opts = [
      kind: :progress_review,
      timeout_ms: @timeout_ms,
      max_estimated_cost_usd: @max_estimated_cost_usd
    ]

    # The same tool-free, supervised request as a host document. It owns
    # the limiter, reservation, timeout, snapshot and usage receipt. No
    # review text enters the conversation as another assistant turn.
    {:ok, %{revision: revision}} = Document.read(state.reversed_entries, @namespace)

    case DocumentRequest.start(state, resume, @namespace, revision, request, build, opts) do
      {:noreply, pending} ->
        %{pending | turns_taken: pending.turns_taken + 1}

      {:reply, {:error, reason}, state} ->
        stop(state, message, "unavailable", unavailable(reason))
    end
  end

  defp objective(state) do
    start = state.evidence.current_run.start_seq

    state.reversed_entries
    |> Stream.take_while(&(&1.seq >= start))
    |> Stream.filter(&(&1.type == :user))
    |> Enum.map(& &1.payload["text"])
    |> case do
      [] ->
        "No objective recorded"

      [text] ->
        Tool.truncate(text, 1_400)

      [latest | rest] ->
        Tool.truncate(List.last(rest), 1_000) <>
          "\nLatest direction: " <> Tool.truncate(latest, 350)
    end
  end

  defp trigger(state) do
    calls = state.wave.recent_calls

    %{
      "trigger" => "cycling",
      "turn" => state.turns_taken,
      "model" => state.model,
      "calls" => Enum.map(calls, &Tool.truncate(&1.call_id, 128)),
      "repeated" => Progress.repeated_indices(calls)
    }
  end

  defp decision(trigger, result, until) do
    {verdict, reason} = verdict(result)

    case verdict do
      "progressing" -> Map.put(record(trigger, verdict, reason, "continue"), "until_turn", until)
      "cancelled" -> record(trigger, verdict, reason, "cancelled")
      _other -> record(trigger, verdict, reason, "stop")
    end
  end

  defp record(trigger, verdict, reason, decision),
    do: Map.merge(trigger, %{"verdict" => verdict, "reason" => reason, "decision" => decision})

  defp verdict({:ok, text}), do: Progress.cycle_verdict(text)
  defp verdict({:error, :timeout}), do: {"timeout", "The progress review timed out."}
  defp verdict(:cancelled), do: {"cancelled", "The turn was cancelled."}
  defp verdict({:error, reason}), do: {"unavailable", unavailable(reason)}

  defp unavailable(:estimate_unavailable_or_too_high),
    do: "The review had no price estimate within its allowance."

  defp unavailable(%{}), do: "The remaining budget could not cover the review."
  defp unavailable(_reason), do: "The progress review was unavailable."

  defp resume(
         state,
         {:ok, %{value: %{"decision" => "continue", "until_turn" => until}}},
         _message
       ) do
    state |> Core.put_wave(:review_until, until) |> Compacting.continue()
  end

  defp resume(state, {:ok, %{value: record}}, message),
    do: ToolWave.stop(state, :no_progress, message <> " · " <> record["reason"])

  defp resume(state, {:error, reason}, message),
    do: stop(state, message, "unavailable", unavailable(reason))

  # Even a check refused before dispatch needs a durable explanation.
  defp stop(state, message, verdict, reason) do
    value = record(trigger(state), verdict, reason, "stop")
    {:ok, %{revision: revision}} = Document.read(state.reversed_entries, @namespace)
    {_, payload} = Document.checkpoint(@namespace, revision, revision, value)

    state
    |> Core.append({:extension_state, payload, nil})
    |> ToolWave.stop(:no_progress, message <> " · " <> reason)
  end
end
