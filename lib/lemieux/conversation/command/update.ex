defmodule Lemieux.Conversation.Command.Update do
  @moduledoc "The host's `/update` action for installed releases and source checkouts."
  alias Lemieux.Conversation.Command

  @behaviour Lemieux.Conversation.Command

  @impl Lemieux.Conversation.Command
  def spec,
    do: %{
      guide: %{
        label: "Update or restart lmx",
        group: "Diagnostics",
        intent: :act,
        note: "Request an application update. A restart may be needed."
      },
      name: "update",
      description: "update lmx or restart and resume to apply config changes",
      action: :update
    }

  @impl Lemieux.Conversation.Command
  def parse(_arguments, %{busy?: true}), do: Command.wait()
  def parse(_arguments, _conversation), do: [:update]

  @impl Lemieux.Conversation.Command
  def perform(acc, _host, _effect), do: acc
end
