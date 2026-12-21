defmodule Lemieux.Memory.Review do
  @moduledoc """
  Host-scheduled review of one durable grant. Nothing runs in the agent loop.
  Only current readable records participate. Identical excerpts suggest
  duplicates. Different excerpts under the same versioned stem (for example,
  `press.v1` and `press.v2`) flag a possible conflict. Neither the timestamp
  nor the suffix proves supersession. Inspect both sources before approval.

  Proposals contain private records including excerpts and any expiry. Keep
  them in the host's review UI. Never project them as transcript evidence.
  Approval withdraws one key, leaving its original source and the suggested
  survivor unchanged. Check external jobs for dependencies on that exact key.
  No keys are renamed, synthesized or promoted between scopes.
  """
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Memory
  alias Lemieux.Memory.Promotion
  alias Lemieux.RepositoryContext.Worker

  @type proposal :: %{kind: :duplicate | :conflict | :stale, retire: map(), keep: map() | nil}
  @defaults [timeout_ms: 500, limit: 32, stale_after_seconds: nil, max_tokens: 0, max_cost_usd: 0]

  @doc """
  Suggests at most `:limit` withdrawals (1–128) within `:timeout_ms` (1–10,000).
  Set `:stale_after_seconds` to include age checks. Token and dollar limits
  are fixed at zero. This pass does no inference.
  """
  @spec propose(memory :: Memory.t(), opts :: keyword()) :: {:ok, [proposal()]} | {:error, term()}
  def propose(memory, opts \\ [])
  def propose(%{target: {:session, _}}, _), do: {:error, :durable_grant_required}

  def propose(memory, opts) do
    with {:ok, opts} <- Keyword.validate(opts, @defaults),
         true <- valid?(opts) do
      work = fn -> inspect_records(memory, opts) end
      with {:ok, result} <- Worker.run(work, opts[:timeout_ms]), do: result
    else
      _ -> {:error, :invalid_budget}
    end
  end

  defp inspect_records(memory, opts) do
    with {:ok, rows} <- Memory.list(memory), do: {:ok, suggestions(rows, opts)}
  end

  defp valid?(opts) do
    opts[:timeout_ms] in 1..10_000 and opts[:limit] in 1..128 and
      (is_nil(opts[:stale_after_seconds]) or opts[:stale_after_seconds] in 1..315_360_000) and
      opts[:max_tokens] == 0 and opts[:max_cost_usd] == 0
  end

  defp suggestions(rows, opts) do
    newest = Enum.sort_by(rows, & &1["source_us"], :desc)

    (pairs(newest, :duplicate, & &1["excerpt"]) ++
       pairs(newest, :conflict, &String.replace(&1["key"], ~r/\.v[0-9]+$/, "")) ++
       aged(newest, opts[:stale_after_seconds]))
    |> Enum.take(opts[:limit])
  end

  defp pairs(rows, kind, group) do
    for {_, [keep | rest]} <- Enum.sort(Enum.group_by(rows, group)),
        retire <- rest,
        kind == :duplicate or retire["excerpt"] != keep["excerpt"],
        do: %{kind: kind, retire: retire, keep: keep}
  end

  defp aged(_, nil), do: []

  defp aged(rows, seconds) do
    cutoff = System.os_time(:microsecond) - seconds * 1_000_000

    for row <- Enum.reverse(rows),
        row["source_us"] <= cutoff,
        do: %{kind: :stale, retire: row, keep: nil}
  end

  @doc """
  Applies one operator-approved withdrawal under the current grant. Both
  rows must still be live and unchanged. A matching tombstone permits retry
  until pruning. Supply the original trusted proposal, never client fields.
  """
  @spec approve(memory :: Memory.t(), proposal :: proposal()) :: :ok | {:error, term()}
  def approve(%{target: {:session, _}}, _), do: {:error, :durable_grant_required}

  def approve(%Memory{scope: scope} = m, %{kind: kind, retire: row, keep: keep}) do
    with true <- valid_row?(row, scope) and valid_peer?(kind, row, keep, scope),
         :ok <- Memory.authorize_review(m, row, keep) do
      withdraw(m, row, keep)
    else
      false -> {:error, :invalid_proposal}
      error -> error
    end
  end

  def approve(_, _), do: {:error, :invalid_proposal}

  defp withdraw(%{promotion: %{}} = m, row, keep) do
    Promotion.withdraw(m, &withdraw(&1, row, keep), [row, keep])
  end

  defp withdraw(m, row, keep), do: Storage.withdraw_reviewed(m.target, row, keep)

  defp valid_peer?(:stale, _, nil, _), do: true

  defp valid_peer?(kind, row, keep, scope),
    do: kind in [:duplicate, :conflict] and valid_row?(keep, scope) and row["key"] != keep["key"]

  defp valid_row?(%{"scope" => scope, "entry_id" => id, "key" => key}, scope),
    do: is_binary(id) and Storage.valid_key?(key)

  defp valid_row?(_, _), do: false
end
