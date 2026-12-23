defmodule Lemieux.Subagent.Budget do
  @moduledoc false

  alias Lemieux.Subagent.Money

  # The in-memory admission process owns concurrent reservations. Its lifetime
  # is shorter than a transcript, so seed it from the root's own spawn/result
  # pairs. An interrupted spawn still owes its full reservation. A group
  # summary repeats the same work and never contributes a second charge.
  @doc "Reconstructs prior delegated usage for the root session."
  @spec history(reversed_entries :: [Lemieux.Entry.t()], root_id :: String.t()) :: map()
  def history(reversed_entries, root_id) do
    initial = %{
      budget_micros: nil,
      budget_requests: nil,
      spent_micros: 0,
      unmeasured_micros: 0,
      spent_requests: 0,
      unmeasured: 0,
      receipts: %{}
    }

    reversed_entries
    |> Enum.reduce(initial, &record(&1, &2, root_id))
    |> Map.delete(:receipts)
  end

  defp record(%{type: :subagent_result, payload: payload}, account, _root_id) do
    key = {payload["group_id"], payload["child_id"]}
    put_in(account.receipts[key], payload["usage"] || %{})
  end

  defp record(%{type: :subagent_spawn, payload: %{"root_session_id" => id} = spawn}, account, id) do
    key = {spawn["group_id"], spawn["child_id"]}
    usage = Map.get(account.receipts, key, %{})
    amount = usage["cost_usd"]
    reserved = Money.to_micros(spawn["reserved_cost_usd"] || 0)
    requests = usage["requests"] || spawn["reserved_requests"] || 0
    cap = if spawn["tree_cost_usd"], do: Money.to_micros(spawn["tree_cost_usd"])

    %{
      account
      | receipts: Map.delete(account.receipts, key),
        budget_micros: narrowest(account.budget_micros, cap),
        budget_requests: narrowest(account.budget_requests, spawn["tree_requests"]),
        spent_micros: account.spent_micros + Money.charge(amount, reserved),
        unmeasured_micros: account.unmeasured_micros + if(is_nil(amount), do: reserved, else: 0),
        spent_requests: account.spent_requests + requests,
        unmeasured: account.unmeasured + if(is_nil(amount), do: 1, else: 0)
    }
  end

  defp record(_entry, account, _root_id), do: account

  @doc "Chooses the tighter of the existing and proposed numeric bounds."
  @spec narrowest(previous :: number() | nil, proposed :: number() | nil) :: number() | nil
  def narrowest(nil, proposed), do: proposed
  def narrowest(previous, nil), do: previous
  def narrowest(previous, proposed), do: min(previous, proposed)

  # A host may apply a request ceiling even to dollar-priced children. Split
  # the remaining allowance only among definitions without their own ceiling.
  @doc "Allocates child request limits within the remaining group allowance."
  @spec request_bounds(requests :: list(), history :: map(), ceiling :: pos_integer() | nil) ::
          [pos_integer() | nil]
  def request_bounds(requests, history, ceiling) do
    bounds = Enum.map(requests, & &1.definition.max_requests)
    unbounded = Enum.count(bounds, &is_nil/1)

    if ceiling && unbounded > 0 do
      available = ceiling - history.spent_requests - Enum.sum(Enum.reject(bounds, &is_nil/1))
      share = max(div(available, unbounded), 1)
      Enum.map(bounds, &(&1 || share))
    else
      bounds
    end
  end
end
