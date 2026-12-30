defmodule Lemieux.CLI.Startup.Display do
  @moduledoc """
  Bridges the release launcher's first line to the native loading frame.

  A local terminal enters its alternate screen before querying enhanced
  keyboard support. A terminal that never replies can leave that screen
  blank for two seconds. Keep the small status visible on both sides of
  the switch. Erase it before the renderer begins computing cell differences.
  The subscription lasts only through the first draw.

  For a timing run the parent reads fixed markers from a separate pipe.
  Elixir includes monotonic microseconds since the VM started, so a probe
  can distinguish the release script from OTP boot without synchronizing
  wall clocks. No arguments, paths or provider data belong in this stream.
  """

  @phases %{
    [:ex_ratatui, :transport, :connect, :start] => :terminal_start,
    [:ex_ratatui, :transport, :connect, :stop] => :terminal_open,
    [:ex_ratatui, :runtime, :init, :stop] => :mounted,
    [:ex_ratatui, :render, :frame, :start] => :drawing,
    [:ex_ratatui, :render, :frame, :stop] => :first_frame
  }

  @doc false
  @spec mark(phase :: atom()) :: :ok
  def mark(phase) do
    if tracing?() do
      elapsed = System.monotonic_time() - :erlang.system_info(:start_time)
      micros = System.convert_time_unit(elapsed, :native, :microsecond)
      IO.binwrite(:stderr, "lmx-startup #{phase} #{micros}\n")
    end

    :ok
  end

  defp tracing?, do: System.get_env("LMX_STARTUP_TRACE") == "1"

  @doc false
  @spec opening(start :: (-> result)) :: result when result: var
  def opening(start) do
    visible? = System.get_env("LMX_STARTING") == "1"

    if visible? or tracing?() do
      attach(start, visible?)
    else
      start.()
    end
  end

  defp attach(start, visible?) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach_many(id, Map.keys(@phases), &__MODULE__.event/4, {id, visible?})

    try do
      start.()
    after
      :telemetry.detach(id)
    end
  end

  @doc false
  @spec event(name :: [atom()], measurements :: map(), metadata :: map(), config :: tuple()) ::
          :ok
  def event(name, _, %{mod: Lemieux.TUI, transport: :local}, {id, visible?}) do
    phase = Map.fetch!(@phases, name)
    if phase == :first_frame, do: :telemetry.detach(id)
    if visible?, do: display(phase)
    mark(phase)
  end

  def event(_name, _measurements, _metadata, _config), do: :ok

  defp display(:terminal_start), do: IO.binwrite(:stdio, "\r\e[K")
  defp display(:terminal_open), do: IO.binwrite(:stdio, "\e[HStarting lmx...\r")
  defp display(:drawing), do: IO.binwrite(:stdio, "\e[H\e[K")
  defp display(_phase), do: :ok
end
