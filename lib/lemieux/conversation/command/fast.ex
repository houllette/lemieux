defmodule Lemieux.Conversation.Command.Fast do
  @moduledoc """
  `/fast [on|off|ultrafast]`: faster service for subsequent requests.

  Bare toggles fast on or any enabled mode off. The session is the authority
  on capability and refuses unsupported modes even when a host lists the
  command. Faster service may cost more and requires provider account access.
  """

  @behaviour Lemieux.Conversation.Command

  alias Lemieux.Conversation
  alias Lemieux.Conversation.Command
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Session

  @impl Lemieux.Conversation.Command
  def spec do
    %{
      guide: %{
        label: "Toggle faster service",
        group: "Model",
        intent: :act,
        note: "Toggle faster service. Use the priority picker to compare tiers.",
        syntax: "[on | off | MODE]",
        example: "off"
      },
      name: "fast",
      description: "compatibility shortcut for faster service (see /priority)",
      accepts_arguments?: true,
      action: {:set_fast_mode, "MODE"}
    }
  end

  @impl Lemieux.Conversation.Command
  def parse(mode, _conversation),
    do: Command.argued(mode, {:set_fast_mode, "toggle"}, :set_fast_mode)

  @impl Lemieux.Conversation.Command
  def perform(acc, host, {:set_fast_mode, mode}) do
    case Session.set_fast_mode(host.session, mode) do
      {:ok, mode} ->
        acc = Dispatch.react(acc, host, {:fast_mode_set, mode})

        hint =
          "applies to the next model request" <>
            if(mode == "off", do: "", else: " · faster service may cost more")

        value = if mode == "fast", do: "On", else: String.capitalize(mode)
        Dispatch.say(acc, host, "fast: #{mode} · #{hint}", value, hint)

      {:error, {:fast_mode_unsupported, model, _mode, supported}} ->
        Dispatch.say(
          acc,
          host,
          "fast mode is unavailable for #{model} · supported: #{Enum.join(["off" | supported], ", ")}"
        )

      {:error, reason} ->
        Dispatch.say(acc, host, "could not set fast mode: #{Conversation.describe(reason)}")
    end
  end
end
