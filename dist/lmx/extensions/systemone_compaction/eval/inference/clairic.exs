defmodule InferenceTrial.Clairic do
  @moduledoc """
  Test extraction locally through the same typed checks as the ReqLLM
  route. The offline worker requires an explicit interpreter and weights.
  A single process owns the port across trials. Charge warm request latency
  inside the trial and report cold startup separately.
  """

  @spec with_worker(opts :: keyword(), run :: function()) :: :ok
  def with_worker(opts, run) do
    if opts[:clairic_python] || opts[:clairic_weights] do
      python = Path.expand(Keyword.fetch!(opts, :clairic_python))
      weights = Path.expand(Keyword.fetch!(opts, :clairic_weights))
      model = opts[:clairic_model] || "clairic-flash"
      true = model in ~w(clairic-flash clairic)
      started = System.monotonic_time(:millisecond)
      {:ok, worker} = Agent.start_link(fn -> start(python, weights, model) end, timeout: 120_000)
      IO.puts("Clairic loaded in #{System.monotonic_time(:millisecond) - started} ms")

      try do
        run.(fn state, fields ->
          packet = JSON.encode!(%{"state" => state, "fields" => fields})

          Agent.get(
            worker,
            fn port ->
              true = Port.command(port, packet)
              read(port)
            end,
            100_000
          )
        end)
      after
        Agent.stop(worker)
      end
    else
      run.(nil)
    end
  end

  defp start(python, weights, model) do
    # Pass no provider credentials into the optional Python runtime.
    unset =
      for key <- Map.keys(System.get_env()),
          key not in ~w(HOME PATH TMPDIR LANG),
          do: {String.to_charlist(key), false}

    port =
      Port.open({:spawn_executable, python}, [
        :binary,
        :exit_status,
        {:packet, 4},
        {:env, unset},
        args: ["-IB", Path.join(__DIR__, "clairic.py"), weights]
      ])

    %{"ready" => ^model} = read(port)
    port
  end

  defp read(port) do
    receive do
      {^port, {:data, data}} -> JSON.decode!(data)
      {^port, {:exit_status, _}} -> raise "Local Clairic worker stopped"
    after
      90_000 -> raise "Local Clairic worker exceeded its deadline"
    end
  end
end
