if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.ContextReport do
    @moduledoc """
    One context bar, with exact counts for the last request and cumulative
    cost. Only the split of sent tokens by byte share is an estimate. An
    unknown limit is not a full window.
    """

    alias Lemieux.{Context, Conversation, Session, TUI}
    alias Lemieux.TUI.{CommandResult, Reports, Transcript}

    @doc false
    @spec open(state :: TUI.t()) :: TUI.t()
    def open(%{session: session, conversation: conversation} = state) do
      context = conversation.context
      cost = Conversation.cost(conversation)

      if context.measured? and is_pid(session) do
        Reports.read(state, "Context", fn -> measured(session, context, cost) end)
      else
        Transcript.append_rows(state, rows(context, [], cost))
      end
    end

    defp measured(session, context, cost) do
      snapshot = Session.snapshot(session)
      # A new request may have arrived since the displayed counters.
      # Do not apportion the old input using the new request's bytes.
      entries = if snapshot.context == context, do: snapshot.entries, else: []
      {:rows, rows(context, entries, cost)}
    end

    defp rows(%{measured?: false} = context, _, cost) do
      limit = if context.window, do: [{"Limit", "#{number(context.window)} tokens"}], else: []
      session = {"Session", reported(context, cost)}

      [
        CommandResult.row("Context", "Unmeasured",
          fields: limit ++ [session],
          hint: if(context.compacted?, do: "Compacted · waiting for usage from the new window")
        )
      ]
    end

    defp rows(context, entries, cost) do
      segments = Context.composition(context, entries)
      estimate? = Enum.any?(segments, &(&1.key in [:system, :tools, :conversation]))

      bar =
        if context.window && segments != [],
          do: [{:context_bar, Enum.map(segments, &{&1.key, &1.fraction})}],
          else: []

      [
        CommandResult.row("Context", position(context)),
        bar,
        {:context_key, Enum.map(segments, &{&1.key, "#{&1.label} #{number(&1.tokens)}"})},
        CommandResult.row("Request", request(Context.current_request(context)),
          fields: [{"Session", total(context, cost)}],
          hint:
            if(estimate?, do: "Input split estimated by byte share · request totals are measured")
        )
      ]
      |> List.flatten()
    end

    defp reported(context, cost) do
      if context.spent.requests == 0 and Context.cumulative(context) == 0,
        do: "No token usage reported",
        else: total(context, cost)
    end

    defp position(%{tokens: count, window: nil}), do: "#{number(count)} tokens · window unknown"

    defp position(%{tokens: count, window: limit}) do
      percent = round(100 * count / limit)
      "#{number(count)} of #{number(limit)} tokens · #{percent}%"
    end

    defp request(current) do
      "#{number(current.input)} uncached in · #{number(current.cached)} cache read · " <>
        "#{number(current.cache_write)} cache write · #{number(current.output)} out"
    end

    defp total(context, cost) do
      delegated = Context.delegated_tokens(context)
      count = Map.get(context.spent, :requests, 0)

      [
        "#{number(Context.cumulative(context))} tokens",
        if(delegated > 0, do: "#{number(delegated)} delegated"),
        if(count == 1, do: "1 request", else: "#{number(count)} requests"),
        cost
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" · ")
    end

    defp number(n), do: String.replace(Integer.to_string(n), ~r/(?<=\d)(?=(?:\d{3})+$)/, ",")
  end
end
