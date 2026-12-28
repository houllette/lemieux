defmodule LemieuxTest.JSONLLock do
  @moduledoc false
  import ExUnit.Callbacks, only: [on_exit: 1]

  defp hostname do
    {:ok, name} = :inet.gethostname()
    List.to_string(name)
  end

  # A process of this machine that is not this VM, alive until the port closes.
  @spec other_process() :: String.t()
  def other_process do
    port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> if Port.info(port), do: Port.close(port) end)
    Integer.to_string(os_pid)
  end

  @spec write_lock(dir :: Path.t(), id :: String.t(), fields :: map()) :: :ok
  def write_lock(dir, id, fields) do
    holder =
      Map.merge(
        %{
          "token" => "written-elsewhere",
          "host" => hostname(),
          "node" => "nonode@nohost",
          "process" => "<0.100.0>",
          "since" => "2026-10-01T08:00:00Z"
        },
        fields
      )

    File.mkdir_p!(dir)
    File.write!(Path.join(dir, id <> ".lock"), JSON.encode!(holder))
  end
end
