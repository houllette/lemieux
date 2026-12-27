defmodule Lemieux.Conversation.Accounting do
  @moduledoc false

  alias Lemieux.Context
  alias Lemieux.Conversation
  alias Lemieux.Conversation.Estimate

  @doc "Restores measured usage without counting it as a new turn."
  @spec restore_usage(conversation :: Conversation.t(), entries :: [map()]) :: Conversation.t()
  def restore_usage(%Conversation{} = conversation, entries) when is_list(entries) do
    direct =
      Enum.flat_map(entries, fn
        %{usage: usage} when is_map(usage) -> [usage]
        _entry -> []
      end)

    usages = direct ++ Context.delegated_usages(entries)

    Enum.reduce(usages, conversation, fn usage, conversation ->
      cost = Map.get(usage, "cost_usd") || Map.get(usage, :cost_usd)

      %{
        conversation
        | measured_spent_usd: add_measured(conversation.measured_spent_usd, cost),
          unmeasured_requests: unmeasured_requests(conversation.unmeasured_requests, cost)
      }
      |> note_usage(usage)
    end)
  end

  @doc "Adds a direct request to both the context position and the running bill."
  @spec record(conversation :: Conversation.t(), usage :: map()) :: Conversation.t()
  def record(conversation, usage) do
    cost = Map.get(usage, "cost_usd") || Map.get(usage, :cost_usd)

    spent =
      case {conversation.spent_usd, cost} do
        {total, cost} when is_number(total) and is_number(cost) -> total + cost
        _unknown -> nil
      end

    context = Context.with_usage(conversation.context, usage)

    %{
      conversation
      | context: context,
        spent_usd: spent,
        measured_spent_usd: add_measured(conversation.measured_spent_usd, cost),
        unmeasured_requests: unmeasured_requests(conversation.unmeasured_requests, cost)
    }
    |> note_usage(usage)
  end

  # Child usage belongs in the bill a person sees for the root run but not in the
  # parent's context position: a child has a fresh transcript, and its tokens will
  # never be sent in the parent's next request. Accumulated here rather than waited
  # for, because waiting was the bug — a fan-out's whole cost appeared only when the
  # children finished, and a cancelled fan-out never got there at all.
  @doc "Accounts for child usage separately from the parent window."
  @spec record_delegated(conversation :: Conversation.t(), usage :: map()) :: Conversation.t()
  def record_delegated(conversation, usage) do
    cost = Map.get(usage, "cost_usd") || Map.get(usage, :cost_usd)

    %{
      conversation
      | context: Context.with_delegated_usage(conversation.context, usage),
        spent_usd: add_cost(conversation.spent_usd, cost),
        measured_spent_usd: add_measured(conversation.measured_spent_usd, cost),
        unmeasured_requests: unmeasured_requests(conversation.unmeasured_requests, cost),
        delegated_spent_usd: add_cost(conversation.delegated_spent_usd, cost),
        delegated_usage?: true
    }
    |> note_usage(usage)
  end

  @doc "Formats the current window position and spend for one status line."
  @spec status(conversation :: Conversation.t() | Context.t()) :: String.t()
  def status(%Conversation{estimated_usd: {_amount, _scale}} = conversation),
    do: [cost(conversation), status(conversation.context)] |> Enum.join(" · ")

  def status(%Conversation{estimate_unknown_reasons: [_ | _]} = conversation),
    do: [cost(conversation), status(conversation.context)] |> Enum.join(" · ")

  def status(%Conversation{cost_bases: ["api_equivalent" | _]} = conversation),
    do: [cost(conversation), status(conversation.context)] |> Enum.join(" · ")

  def status(%Conversation{context: context} = conversation) do
    [status(context), cost(conversation)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  def status(%Context{} = context),
    do: "#{position(context)} · session #{tokens(Context.cumulative(context))} tok"

  # Labelled, because this used to be the status line's last segment — where a
  # bare ratio read as the window because of the three labelled numbers in
  # front of it. It is the first segment now, and `Lemieux.Context.describe/1`
  # only says the word itself for the unmeasured case.
  defp position(%Context{compacted?: true, window: nil}), do: "context ?"
  defp position(%Context{compacted?: true, window: window}), do: "context ?/#{tokens(window)}"
  defp position(%Context{measured?: false, window: nil}), do: "context ?"
  defp position(%Context{measured?: false, window: window}), do: "context ?/#{tokens(window)}"
  defp position(%Context{} = context), do: "context " <> Context.describe(context)

  @doc "Combines window details and cost for the context command."
  @spec context_report(conversation :: Conversation.t()) :: String.t()
  def context_report(%Conversation{context: context} = conversation) do
    Context.details(context) <>
      "\n" <>
      context_cost(conversation) <>
      estimate_details(conversation)
  end

  defp context_cost(%Conversation{cost_bases: ["api_equivalent" | _]} = conversation),
    do:
      "  Reference total  #{cost(conversation)}\n" <>
        "  Basis            illustrative catalog USD; subscription fees and quota are separate\n" <>
        "  Tariffs          #{Enum.join(conversation.cost_references, ", ")}"

  defp context_cost(%Conversation{spent_usd: spent, delegated_spent_usd: delegated})
       when is_number(spent) and is_number(delegated) and delegated > 0,
       do: "  Cost             #{usd(spent)} (#{usd(delegated)} delegated)"

  defp context_cost(%Conversation{spent_usd: spent}) when is_number(spent),
    do: "  Cost             #{usd(spent)}"

  defp context_cost(%Conversation{delegated_usage?: true}),
    do: "  Cost             unmeasured (includes delegated work)"

  defp context_cost(_conversation), do: "  Cost             unmeasured"

  @doc "Formats a measured, estimated or unknown session cost."
  @spec cost(conversation :: Conversation.t()) :: String.t()
  def cost(%Conversation{estimated_usd: {_amount, _scale}} = conversation),
    do: estimated_cost(conversation)

  def cost(%Conversation{estimate_unknown_reasons: [_ | _] = reasons} = conversation) do
    unknown = "estimated cost: unknown (#{Enum.join(reasons, ", ")})"

    if conversation.measured_spent_usd > 0,
      do:
        unknown <>
          " + measured cost: #{measured_display(measured_decimal(conversation.measured_spent_usd))}",
      else: unknown
  end

  def cost(%Conversation{cost_bases: ["api_equivalent" | rest], spent_usd: spent}) do
    label = if rest == [], do: "API-equivalent estimate", else: "cost + API-equivalent estimate"
    label <> ": " <> if(is_number(spent), do: usd(spent), else: "unknown")
  end

  def cost(%Conversation{spent_usd: spent, delegated_spent_usd: delegated})
      when is_number(spent) and is_number(delegated) and delegated > 0,
      do: "#{usd(spent)} incl. #{usd(delegated)} delegated"

  def cost(%Conversation{spent_usd: spent}) when is_number(spent), do: usd(spent)

  def cost(%Conversation{delegated_usage?: true}), do: "cost unmeasured incl. delegated"

  def cost(%Conversation{}), do: "cost unmeasured"

  @doc "Resets the context position and charges a summary only when usage was reported."
  @spec after_compaction(conversation :: Conversation.t(), usage :: map() | nil) ::
          Conversation.t()
  def after_compaction(conversation, usage) do
    context = Context.after_compaction(conversation.context, usage)

    if is_map(usage) do
      cost = Map.get(usage, "cost_usd") || Map.get(usage, :cost_usd)

      %{
        conversation
        | context: context,
          spent_usd: add_cost(conversation.spent_usd, cost),
          measured_spent_usd: add_measured(conversation.measured_spent_usd, cost),
          unmeasured_requests: unmeasured_requests(conversation.unmeasured_requests, cost)
      }
      |> note_usage(usage)
    else
      %{conversation | context: context}
    end
  end

  defp add_cost(total, cost) when is_number(total) and is_number(cost), do: total + cost
  defp add_cost(_total, _cost), do: nil

  defp add_measured(total, cost) when is_number(cost), do: total + cost
  defp add_measured(total, _cost), do: total

  defp unmeasured_requests(count, cost) when is_number(cost), do: count
  defp unmeasured_requests(count, _cost), do: count + 1

  defp token_total(conversation, usage) do
    {input, output, complete} = Context.display_tokens(usage)

    {previous_in, previous_out, previous_complete} =
      conversation.context.live_usage.tokens || {0, 0, true}

    {previous_in + input, previous_out + output, previous_complete and complete}
  end

  defp decimal_total(conversation, usage) do
    # A floating-point subtotal like 0.1 + 0.2 can round up to $0.31.
    # Keep decimal precision for presentation without touching the budget.
    case usage["cost_usd"] || usage[:cost_usd] do
      amount when is_number(amount) and amount >= 0 ->
        Estimate.add(
          conversation.context.live_usage.measured_decimal_usd || {0, 0},
          Estimate.from_number(amount)
        )

      _ ->
        conversation.context.live_usage.measured_decimal_usd
    end
  end

  defp note_usage(conversation, usage) do
    bases =
      case usage["cost_basis"] do
        "api_equivalent" -> ["api_equivalent"]
        "mixed" -> ["api_equivalent", "metered"]
        _other -> ["metered"]
      end

    references =
      case usage["cost_reference"] do
        value when is_binary(value) -> [value]
        _none -> []
      end

    live = %{
      tokens: token_total(conversation, usage),
      measured_decimal_usd: decimal_total(conversation, usage)
    }

    %{
      conversation
      | context: %{conversation.context | live_usage: live},
        cost_bases: Enum.sort(Enum.uniq(conversation.cost_bases ++ bases)),
        cost_references: Enum.uniq(conversation.cost_references ++ references)
    }
  end

  @doc "Records each illustrated route price once, independently of billed usage."
  @spec note_estimate(conversation :: Conversation.t(), observation :: map()) :: Conversation.t()
  def note_estimate(conversation, %{"request_id" => id, "data" => data})
      when is_binary(id) and is_map(data) do
    if MapSet.member?(conversation.observed_request_ids, id) do
      conversation
    else
      conversation
      |> Map.put(:observed_request_ids, MapSet.put(conversation.observed_request_ids, id))
      |> record_estimate(data)
    end
  end

  def note_estimate(conversation, _observation), do: conversation

  defp record_estimate(conversation, %{"state" => "estimated", "amount" => amount} = data) do
    case Estimate.parse(amount) do
      {:ok, parsed} ->
        current = conversation.estimated_usd || {0, 0}

        conversation
        |> Map.put(:estimated_usd, Estimate.add(current, parsed))
        |> Map.update!(:estimated_requests, &(&1 + 1))
        |> estimate_metadata(data)

      :error ->
        record_estimate(conversation, %{"state" => "unknown", "reason" => "invalid_estimate"})
    end
  end

  defp record_estimate(conversation, %{"state" => "unknown", "reason" => reason} = data)
       when is_binary(reason) do
    conversation
    |> Map.update!(:estimate_unknown_reasons, &Enum.uniq(&1 ++ [reason]))
    |> estimate_metadata(data)
  end

  defp record_estimate(conversation, _data), do: conversation

  defp estimate_metadata(conversation, data) do
    source =
      case {data["reference_provider"], data["reference_source"]} do
        {provider, reference} when is_binary(provider) and is_binary(reference) ->
          ["#{provider} / #{reference}"]

        _missing ->
          []
      end

    excludes =
      case data["excludes"] do
        values when is_list(values) -> Enum.filter(values, &is_binary/1)
        _missing -> []
      end

    %{
      conversation
      | estimate_sources: Enum.uniq(conversation.estimate_sources ++ source),
        estimate_excludes: Enum.uniq(conversation.estimate_excludes ++ excludes)
    }
  end

  defp estimated_cost(conversation) do
    estimate = "estimated cost: $" <> Estimate.format(conversation.estimated_usd)
    measured = conversation.measured_spent_usd

    cond do
      measured > 0 and complete_estimate?(conversation) ->
        measured_decimal = measured_decimal(measured)
        total = Estimate.add(conversation.estimated_usd, measured_decimal)

        estimate <>
          " + measured cost: #{measured_display(measured_decimal)}" <>
          " (≈ total cost: $#{Estimate.format(total)})"

      measured > 0 ->
        estimate <>
          " + measured cost: #{measured_display(measured_decimal(measured))} " <>
          "(≈ total cost: unknown#{unknown_suffix(conversation)})"

      complete_estimate?(conversation) ->
        estimate

      true ->
        estimate <> " + unknown estimate#{unknown_suffix(conversation)}"
    end
  end

  defp complete_estimate?(conversation),
    do:
      conversation.estimate_unknown_reasons == [] and
        conversation.estimated_requests >= conversation.unmeasured_requests

  defp unknown_suffix(%{estimate_unknown_reasons: []}), do: ""

  defp unknown_suffix(%{estimate_unknown_reasons: reasons}),
    do: ": " <> Enum.join(reasons, ", ")

  defp measured_decimal(measured) do
    {:ok, decimal} = Estimate.parse(:erlang.float_to_binary(measured / 1, decimals: 9))
    decimal
  end

  defp measured_display(decimal) do
    case decimal |> Estimate.format() |> String.split(".", parts: 2) do
      [whole] -> "$" <> whole <> ".0000"
      [whole, fraction] -> "$" <> whole <> "." <> String.pad_trailing(fraction, 4, "0")
    end
  end

  defp estimate_details(%Conversation{estimated_usd: nil, estimate_unknown_reasons: []}),
    do: ""

  defp estimate_details(conversation) do
    source =
      case conversation.estimate_sources do
        [] -> ""
        values -> "\n  Reference        " <> Enum.join(values, ", ")
      end

    exclusions =
      case conversation.estimate_excludes do
        [] ->
          ""

        values ->
          "\n  Excludes         " <>
            Enum.map_join(values, ", ", &String.replace(&1, "_", " "))
      end

    "\n  API equivalent   #{cost(conversation)}" <>
      source <>
      exclusions <>
      "\n  Illustrative at current catalog rates; may change when the catalog changes."
  end

  defp usd(spent), do: "$" <> :erlang.float_to_binary(spent / 1, decimals: 4)

  @doc "Abbreviates a token count for a status or compaction message."
  @spec tokens(amount :: non_neg_integer()) :: String.t()
  def tokens(amount) when amount < 1_000, do: Integer.to_string(amount)
  def tokens(amount) when amount < 1_000_000, do: compact(amount / 1_000) <> "k"
  def tokens(amount), do: compact(amount / 1_000_000) <> "m"

  defp compact(amount), do: :erlang.float_to_binary(amount, decimals: 1)
end
