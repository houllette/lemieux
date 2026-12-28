defmodule LemieuxTest.Wave do
  @moduledoc false
  @behaviour Lemieux.Conversation.Command

  @impl Lemieux.Conversation.Command
  def spec do
    %{
      name: "wave",
      aliases: ["hi"],
      description: "wave at the room",
      accepts_arguments?: true,
      action: {:wave, nil}
    }
  end

  @impl Lemieux.Conversation.Command
  def parse("", _conversation), do: [{:wave, nil}]
  def parse(whom, _conversation), do: [{:wave, String.trim(whom)}]

  @impl Lemieux.Conversation.Command
  def perform(acc, _host, _effect), do: acc
end
