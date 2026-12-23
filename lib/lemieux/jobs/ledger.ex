defmodule Lemieux.Jobs.Ledger do
  @moduledoc false
  alias Lemieux.JobBudget
  alias Lemieux.Jobs.Journal

  # The session is given the shared ledger instead of starting its own.
  # Persist the effective policy before dispatch so a later host cannot
  # loosen a prior attempt's ceilings, even after an interrupted start.
  @doc "Resolves the job's resource limits and current overrides."
  @spec limits(job :: map(), opts :: keyword()) :: map()
  def limits(job, opts) do
    submitted = job["intent"]["limits"]
    previous = get_in(job, ["limits", "effective"]) || %{}
    harness = opts[:harness]

    worker =
      [opts[:job_limits], harness && harness.job_limits]
      |> Enum.reduce(%{}, fn limits, acc ->
        values =
          for {key, value} <- limits || [],
              key in [:max_cost_usd, :max_requests],
              not is_nil(value),
              into: %{},
              do: {to_string(key), value}

        stricter(acc, values)
      end)

    %{
      "submitted" => submitted,
      "worker" => worker,
      "previous" => previous,
      "effective" => submitted |> stricter(previous) |> stricter(worker)
    }
  end

  defp stricter(left, right), do: Map.merge(left, right, fn _key, a, b -> min(a, b) end)

  @doc "Starts accounting for the job using the journal and execution handle."
  @spec start(
          journal :: Journal.t(),
          job :: map(),
          execution :: Lemieux.Execution.t(),
          runtime :: atom()
        ) ::
          {:ok, pid()} | {:error, term()}
  def start(journal, job, execution, runtime) do
    key = "budget-" <> job["id"]

    {recorded, revision} =
      case Journal.read(journal, key) do
        {:ok, record} -> {record.value, record.revision}
        {:error, :not_found} -> {%{}, 0}
        {:error, reason} -> raise "could not read job budget: #{inspect(reason)}"
      end

    effective = job["limits"]["effective"]
    recorded = recorded |> Map.merge(effective) |> Map.put("epoch", job["epoch"])
    {:ok, _record} = Journal.write(journal, key, revision, recorded)
    manager = self()

    persist = fn snapshot -> persist(journal, key, job["epoch"], manager, snapshot) end

    limits =
      for {key, value} <- effective,
          do: {limit_key(key), value}

    options =
      limits ++ [recorded: recorded, persist: persist, execution: execution, owner: manager]

    DynamicSupervisor.start_child(
      Lemieux.Supervisor.background_supervisor(runtime),
      {JobBudget, options}
    )
  end

  @doc "Reads the latest persisted budget snapshot for the job."
  @spec snapshot(journal :: Journal.t(), id :: String.t()) ::
          {:ok, map() | nil} | {:error, term()}
  def snapshot(journal, id) do
    case Journal.read(journal, "budget-" <> id) do
      {:ok, record} -> {:ok, Map.delete(record.value, "epoch")}
      {:error, :not_found} -> {:ok, nil}
      {:error, reason} -> {:error, {:budget_unavailable, reason}}
    end
  end

  defp persist(journal, key, epoch, manager, snapshot) do
    if not Process.alive?(manager), do: exit(:job_host_down)
    {:ok, _record} = Journal.update(journal, key, &persisted(&1, epoch, snapshot))
    :ok
  end

  defp persisted(current, epoch, snapshot) do
    if current["epoch"] != epoch, do: exit(:stale_job_budget)
    snapshot |> Lemieux.Contract.json() |> Map.put("epoch", epoch)
  end

  defp limit_key("max_requests"), do: :max_requests
  defp limit_key("max_cost_usd"), do: :max_cost_usd
end
