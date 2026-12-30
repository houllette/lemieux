defmodule Lemieux.TUI.Cost do
  @moduledoc "Compact display-only USD totals. Accounting keeps its original precision."

  alias Lemieux.Conversation
  alias Lemieux.Conversation.Estimate

  @doc "Formats the session total, preserving incomplete and estimated accounting."
  @spec format(conversation :: Conversation.t()) :: String.t()
  def format(conversation) do
    case value(conversation) do
      {known, 0} -> "cost: #{known} known · partial"
      {known, 1} -> "cost: #{known} known · 1 unpriced req"
      {known, n} -> "cost: #{known} known · #{n} unpriced reqs"
      amount -> "cost: " <> amount
    end
  end

  @doc "A single, indivisible cost field for the completed turn."
  @spec compact(conversation :: Conversation.t()) :: String.t()
  def compact(conversation) do
    case value(conversation) do
      {known, 0} -> known <> " partial"
      {known, n} -> "#{known} known + #{n} unpriced"
      "unknown" -> "cost unknown"
      amount -> amount
    end
  end

  defp value(%Conversation{estimated_usd: {_amount, _scale}} = conversation) do
    if conversation.estimate_unknown_reasons == [] and
         conversation.estimated_requests >= conversation.unmeasured_requests do
      measured = subtotal(conversation)
      total = Estimate.add(conversation.estimated_usd, measured)
      "~" <> money(total)
    else
      incomplete(conversation)
    end
  end

  defp value(%Conversation{estimate_unknown_reasons: [_ | _]} = conversation),
    do: incomplete(conversation)

  defp value(%Conversation{spent_usd: amount, cost_bases: bases} = conversation)
       when is_number(amount) do
    marker = if "api_equivalent" in bases, do: "~", else: ""
    marker <> money(decimal(conversation) || amount)
  end

  defp value(conversation), do: incomplete(conversation)

  defp incomplete(%{measured_spent_usd: amount} = conversation) when amount > 0 do
    marker = if "api_equivalent" in conversation.cost_bases, do: "~", else: ""
    {marker <> money(subtotal(conversation)), conversation.unmeasured_requests}
  end

  defp incomplete(_conversation), do: "unknown"

  defp decimal(%{context: nil}), do: nil
  defp decimal(conversation), do: conversation.context.live_usage.measured_decimal_usd

  defp subtotal(conversation),
    do: decimal(conversation) || Estimate.from_number(conversation.measured_spent_usd)

  defp money({amount, scale}) do
    divisor = Integer.pow(10, scale)
    cents = div(amount * 100 + divisor - 1, divisor)
    dollars(cents)
  end

  # Multiply the shortest decimal representation as integers. Multiplying a
  # float first makes an exact $0.07 look like a fractional cent; rounding
  # with an epsilon instead discards sufficiently small real fractions.
  defp money(amount), do: amount |> Estimate.from_number() |> money()

  defp dollars(cents),
    do: "$#{div(cents, 100)}." <> String.pad_leading(Integer.to_string(rem(cents, 100)), 2, "0")
end
