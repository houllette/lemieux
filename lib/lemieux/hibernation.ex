defmodule Lemieux.Hibernation do
  @moduledoc false

  # Let OTP return unused heap space between bursts without a timer message
  # or a sweeper per session. This is a GC decision only. Logical deadlines
  # still use Lemieux.Clock and their messages wake a sleeping server.
  @doc "Validates the process idle interval, defaulting to one minute."
  @spec after_ms!(opts :: keyword()) :: timeout()
  def after_ms!(opts) do
    case Keyword.get(opts, :hibernate_after, :timer.minutes(1)) do
      :infinity -> :infinity
      ms when ms in 0..4_294_967_295 -> ms
      _ -> raise ArgumentError, ":hibernate_after must be 0..4294967295 milliseconds or :infinity"
    end
  end
end
