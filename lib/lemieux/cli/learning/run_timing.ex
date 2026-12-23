defmodule Lemieux.CLI.Learning.RunTiming do
  @moduledoc false

  @doc "Runs an operation and reports its phase duration when a collector is present."
  @spec measure(collector :: pid() | nil, phase :: String.t(), operation :: (-> result)) :: result
        when result: var
  def measure(nil, _phase, operation), do: operation.()

  def measure(collector, phase, operation) do
    started = System.monotonic_time(:microsecond)

    try do
      operation.()
    after
      elapsed = System.monotonic_time(:microsecond) - started
      Agent.update(collector, &Map.update(&1, phase, elapsed, fn us -> us + elapsed end))
    end
  end
end
