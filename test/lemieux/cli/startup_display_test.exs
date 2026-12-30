defmodule Lemieux.CLI.Startup.DisplayTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lemieux.CLI.Startup.Display
  alias LemieuxTest.GlobalState

  @connect [:ex_ratatui, :transport, :connect]
  @frame [:ex_ratatui, :render, :frame]
  @local %{mod: Lemieux.TUI, transport: :local}

  setup do
    GlobalState.clear_env(~w(LMX_STARTING LMX_STARTUP_TRACE))
    :ok
  end

  test "the launcher's line survives terminal negotiation and goes away before drawing" do
    System.put_env("LMX_STARTING", "1")

    {result, output} =
      with_io(fn ->
        Display.opening(fn ->
          :telemetry.execute(@connect ++ [:stop], %{}, %{@local | transport: :virtual})
          :telemetry.execute(@connect ++ [:start], %{}, @local)
          :telemetry.execute(@connect ++ [:stop], %{}, @local)
          :telemetry.execute(@frame ++ [:start], %{}, @local)
          :telemetry.execute(@frame ++ [:stop], %{}, @local)
          :telemetry.execute(@frame ++ [:start], %{}, @local)
          :opened
        end)
      end)

    assert result == :opened
    assert output == "\r\e[K\e[HStarting lmx...\r\e[H\e[K"
  end

  test "tracing without a launcher emits fixed phases only once on stderr" do
    System.put_env("LMX_STARTUP_TRACE", "1")

    trace =
      capture_io(:stderr, fn ->
        assert "" ==
                 capture_io(fn ->
                   Display.opening(fn ->
                     for _ <- 1..2 do
                       :telemetry.execute(@frame ++ [:stop], %{}, @local)
                     end
                   end)
                 end)
      end)

    assert trace =~ ~r/\Almx-startup first_frame \d+\n\z/
  end

  test "failed terminal setup leaves no handler on a later screen" do
    System.put_env("LMX_STARTING", "1")
    assert_raise RuntimeError, fn -> Display.opening(fn -> raise "terminal failed" end) end
    assert capture_io(fn -> :telemetry.execute(@connect ++ [:stop], %{}, @local) end) == ""
  end
end
