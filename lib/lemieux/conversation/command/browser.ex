defmodule Lemieux.Conversation.Command.Browser do
  @moduledoc """
  Opens the CLI host's browser editor. The host registers this command
  independently of the extension so it is available even when browsing is off.
  """

  @behaviour Lemieux.Conversation.Command
  alias Lemieux.Conversation
  alias Lemieux.Conversation.Command

  @impl true
  def spec,
    do: %{
      guide: %{
        label: "Configure browser access",
        group: "Tools",
        intent: :inspect,
        note: "Review the browser engine, permitted destinations and limits for this session."
      },
      name: "browser",
      description: "enable or configure browser access, engine and origins",
      action: :browser_settings
    }

  @impl true
  def parse("", %Conversation{busy?: true}), do: Command.wait()
  def parse("", _conversation), do: [:browser_settings]
  def parse(_, _conversation), do: [{:say, "Use /browser to edit the settings."}]

  @impl true
  def perform(acc, _host, _effect), do: acc
end
