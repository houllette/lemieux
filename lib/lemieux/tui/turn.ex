# A turn's clock, usage, and summary are updated together.
if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Turn do
    @moduledoc "Tracks a TUI turn's activity and measured token usage."

    alias Lemieux.TUI
    alias Lemieux.TUI.Activity
    alias Lemieux.TUI.Cost
    alias Lemieux.TUI.Followup
    alias Lemieux.TUI.Processing
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.Transcript

    @tick_ms 250

    @doc false
    @spec started(state :: TUI.t()) :: TUI.t()
    def started(state) do
      state
      |> put_in([Access.key!(:conversation), Access.key!(:busy?)], true)
      |> start_processing()
    end

    @doc false
    @spec start_processing(TUI.t()) :: TUI.t()
    def start_processing(%TUI{turn: %{started_at: started}} = state)
        when is_integer(started),
        do: state

    def start_processing(state) do
      token = make_ref()
      Process.send_after(self(), {:activity_tick, token}, @tick_ms)

      %{
        state
        | turn: %{
            idle_turn()
            | started_at: state.clock.(),
              tick: token,
              frame: 2,
              label: Processing.pick(state.status.words)
          }
      }
    end

    @doc false
    @spec finish_processing(TUI.t()) :: TUI.t()
    def finish_processing(%TUI{turn: %{started_at: nil}} = state),
      do: stop_processing(state)

    def finish_processing(state) do
      state
      |> Transcript.append_rows([{:summary, summaries(state)}])
      |> stop_processing()
    end

    # Capture the totals once. A later resize can reveal the full breakdown
    # without picking up the cost of subsequent turns. Keep partial prices
    # together even though their detailed label also contains a separator.
    defp summaries(state) do
      elapsed = Activity.duration(Screen.elapsed(state))
      usage = state.turn.usage
      requests = plural(usage.requests, "req")

      tokens =
        if usage.measured?, do: "#{compact_number(usage.tokens)} tok", else: "tokens unmeasured"

      tools = plural(usage.tool_calls, "tool")
      speed = rate(usage.rate)
      cost = Cost.compact(state.conversation)

      [
        [
          elapsed,
          requests,
          processing_tokens(usage),
          plural(usage.tool_calls, "tool call"),
          speed && "avg " <> speed,
          Cost.format(state.conversation)
        ],
        [
          elapsed,
          requests,
          tokens,
          tools,
          speed && String.replace_suffix(speed, ".0 tok/s", " tok/s"),
          cost
        ],
        [elapsed, requests, tokens, tools, cost],
        [elapsed, requests, tokens, cost],
        [elapsed, tokens, cost],
        [elapsed, requests, tokens],
        [elapsed, tokens],
        [elapsed]
      ]
      |> Enum.map(fn fields -> fields |> Enum.reject(&is_nil/1) |> Enum.join(" · ") end)
      |> Enum.dedup()
    end

    # The spinner's timer. Only the running turn's own token advances it; a turn
    # that ended between ticks winds down here rather than spinning on.
    @doc false
    @spec tick(TUI.t(), reference()) :: {:noreply, TUI.t()}
    def tick(%TUI{turn: %{tick: token}} = state, token) do
      if state.conversation.busy? do
        Process.send_after(self(), {:activity_tick, token}, @tick_ms)
        {:noreply, put_in(state.turn.frame, state.turn.frame + 1)}
      else
        {:noreply, stop_processing(state)}
      end
    end

    def tick(state, _token), do: {:noreply, state}

    # Signals and usage survive: the summary line and the follow-up hint are both
    # drawn about a turn that has ended. The line being written is closed here too —
    # a fence the model never closed should not stay open across the next prompt.
    @doc false
    @spec stop_processing(TUI.t()) :: TUI.t()
    def stop_processing(state),
      do: %{
        Transcript.finish_line(state)
        | turn: %{state.turn | started_at: nil, tick: nil, frame: 0, phase: nil, delegation: nil}
      }

    @doc false
    @spec idle_turn() :: TUI.turn()
    def idle_turn do
      %{
        started_at: nil,
        tick: nil,
        frame: 0,
        label: nil,
        usage: empty_processing_usage(),
        signals: Followup.empty(),
        phase: nil,
        delegation: nil,
        compacting: nil
      }
    end

    defp empty_processing_usage do
      %{
        input: 0,
        cache_read: 0,
        cache_write: 0,
        cache_reporting: %{"read" => true, "write" => true},
        output: 0,
        tokens: 0,
        requests: 0,
        tool_calls: 0,
        cost_usd: nil,
        rate: {0, 0},
        measured?: false
      }
    end

    @doc false
    @spec add_usage(TUI.processing_usage(), map()) :: TUI.processing_usage()
    def add_usage(current, usage) do
      cached = usage_count(usage, "cache_read_tokens")
      cache_write = usage_count(usage, "cache_write_tokens")
      input = usage_count(usage, "input_tokens")

      input =
        if Map.get(usage, "input_includes_cached") in [true, "true"],
          do: max(input - cached - cache_write, 0),
          else: input

      output = usage_count(usage, "output_tokens")
      tokens = input + cached + cache_write + output
      cost = Map.get(usage, "cost_usd")

      %{
        input: current.input + input,
        cache_read: current.cache_read + cached,
        cache_write: current.cache_write + cache_write,
        cache_reporting: %{
          "read" => cache_known?(current, usage, "read", cached),
          "write" => cache_known?(current, usage, "write", cache_write)
        },
        output: current.output + output,
        tokens: current.tokens + tokens,
        requests: current.requests + 1,
        tool_calls: current.tool_calls,
        cost_usd: add_cost(current, cost),
        rate: Map.get(current, :rate, {0, 0}),
        measured?: true
      }
    end

    @doc false
    @spec rate_sample(map() | nil) :: {non_neg_integer(), non_neg_integer()}
    def rate_sample(%{"output_tokens" => tokens, "request_duration_us" => duration} = usage)
        when is_integer(tokens) and tokens >= 0 and is_integer(duration) and duration > 0 do
      case usage["usage_reported"] do
        false -> {0, 0}
        %{"output" => false} -> {0, 0}
        _reported -> {tokens, duration}
      end
    end

    def rate_sample(_usage), do: {0, 0}

    @doc false
    @spec add_sample({non_neg_integer(), non_neg_integer()}, map() | nil) ::
            {non_neg_integer(), non_neg_integer()}
    def add_sample({tokens, duration}, usage) do
      {next_tokens, next_duration} = rate_sample(usage)
      {tokens + next_tokens, duration + next_duration}
    end

    @doc false
    @spec rate({non_neg_integer(), non_neg_integer()}) :: String.t() | nil
    def rate({_tokens, 0}), do: nil

    def rate({tokens, duration}),
      do: :erlang.float_to_binary(tokens * 1_000_000 / duration, decimals: 1) <> " tok/s"

    defp usage_count(usage, key) do
      case Map.get(usage, key) do
        value when is_integer(value) and value >= 0 -> value
        value when is_float(value) and value >= 0 -> trunc(value)
        _other -> 0
      end
    end

    defp add_cost(%{measured?: false}, cost) when is_number(cost), do: cost

    defp add_cost(%{cost_usd: total}, cost) when is_number(total) and is_number(cost),
      do: total + cost

    defp add_cost(_usage, _cost), do: nil

    defp processing_tokens(%{measured?: false}), do: "tokens unmeasured"

    defp processing_tokens(usage) do
      "#{compact_number(usage.tokens)} tokens this turn " <>
        "(#{compact_number(usage.input)} in · " <>
        "cache read #{cache_total(usage.cache_read, usage.cache_reporting["read"])}, " <>
        "write #{cache_total(usage.cache_write, usage.cache_reporting["write"])} · " <>
        "#{compact_number(usage.output)} out)"
    end

    defp cache_known?(current, usage, key, count),
      do:
        current.cache_reporting[key] and
          (count > 0 or get_in(usage, ["cache_reporting", key]) == true)

    defp cache_total(tokens, true), do: compact_number(tokens)
    defp cache_total(0, false), do: "unavailable"
    defp cache_total(tokens, false), do: ">=" <> compact_number(tokens)

    defp plural(1, noun), do: "1 #{noun}"
    defp plural(amount, noun), do: "#{amount} #{noun}s"

    @doc false
    @spec compact_number(non_neg_integer()) :: String.t()
    defdelegate compact_number(amount), to: Lemieux.Conversation.Accounting, as: :tokens
  end
end
