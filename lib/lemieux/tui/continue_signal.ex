defmodule Lemieux.TUI.ContinueSignal do
  @moduledoc false
  @behaviour :gen_event

  # System.trap_signal does not accept SIGCONT. OTP's tty reader already
  # enables this signal on the VM's signal server. Subscribe for just the
  # standalone screen's lifetime, including on OTP boots without a tty reader.
  @doc "Subscribes the standalone screen to terminal resume signals."
  @spec watch() :: :ok
  def watch do
    :ok = :os.set_signal(:sigcont, :handle)
    :gen_event.add_sup_handler(:erl_signal_server, {__MODULE__, self()}, self())
  end

  @impl true
  def init(screen), do: {:ok, screen}

  @impl true
  def handle_event(:sigcont, screen) do
    send(screen, :terminal_continued)
    {:ok, screen}
  end

  def handle_event(_signal, screen), do: {:ok, screen}

  @impl true
  def handle_call(_request, screen), do: {:ok, :ok, screen}
end
