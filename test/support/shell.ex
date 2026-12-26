defmodule LemieuxTest.Shell do
  @moduledoc false

  @doc """
  `value` as a single word for a POSIX shell, whatever it contains.

  For tests that build a command line around a path. The paths are under the
  checkout, so they contain whatever the checkout's own path does: a clone in
  `My Projects/lemieux` split an unquoted path in two, and the hook and timeout
  tests that interpolated one failed there and nowhere else (2026-10-02).
  Single quotes keep everything literal except a single quote, which closes
  the string, is escaped, and opens it again.
  """
  @spec quoted(value :: String.t()) :: String.t()
  def quoted(value) when is_binary(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  @doc "Wait for OS exit, even when a dead child has not yet been reaped."
  @spec wait_for_exit(pid :: String.t(), python :: Path.t()) :: :ok | {:error, String.t()}
  def wait_for_exit(pid, python \\ "python3") do
    if running?(pid, python, ExUnit.configuration()[:assert_receive_timeout]),
      do: {:error, "process #{pid} is still running"},
      else: :ok
  end

  @doc "Check liveness without counting a zombie as a running process."
  @spec running?(pid :: String.t()) :: boolean()
  def running?(pid), do: running?(pid, "python3", 0)

  defp running?(pid, python, timeout) do
    fixture = Path.expand("../fixtures/wait_process.py", __DIR__)

    {result, 0} =
      System.cmd(python, [fixture, pid, Integer.to_string(timeout)], stderr_to_stdout: true)

    case String.trim(result) do
      "running" -> true
      "exited" -> false
    end
  end
end
