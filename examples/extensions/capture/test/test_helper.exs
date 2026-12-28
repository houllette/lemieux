# Personal CLI settings must never change what a deterministic test writes.
System.put_env("LMX_CONFIG", "none")

# Every session here runs against `Lemieux.Providers.Scripted`; a longer
# `assert_receive` costs nothing when the assertion passes and keeps a busy
# machine from failing a test that was going to pass.
ExUnit.start(assert_receive_timeout: 1_000)

defmodule CaptureExtension.TranscriptFixtures do
  alias Lemieux.Entry

  @spec user(text :: String.t()) :: Entry.t()
  def user(text), do: Entry.new(:user, %{"text" => text})

  @spec assistant(text :: String.t()) :: Entry.t()
  def assistant(text),
    do: Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => text}]})

  @spec bash_call(id :: String.t(), command :: String.t()) :: Entry.t()
  def bash_call(id, command) do
    Entry.new(:assistant, %{
      "content" => [],
      "tool_calls" => [%{"id" => id, "name" => "bash", "arguments" => %{"command" => command}}]
    })
  end

  @spec bash_result(id :: String.t(), exit_status :: integer()) :: Entry.t()
  def bash_result(id, exit_status) do
    Entry.new(:tool_result, %{
      "call_id" => id,
      "name" => "bash",
      "arguments" => %{},
      "output" => "[exit status #{exit_status}]",
      "error" => false,
      "structured_content" => %{"status" => "exited", "exit_status" => exit_status}
    })
  end
end
