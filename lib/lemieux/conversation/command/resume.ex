defmodule Lemieux.Conversation.Command.Resume do
  @moduledoc """
  `/resume [SESSION | all]`: continue a stored session in this sitting.

  Bare, it lists this directory's sessions, most recently active first —
  the ones a person in this repository is most likely looking for — and
  `all` lists every stored session. With an id or a name it switches, once
  the turn is over: a resume mid-turn would abandon the work under it.
  Performed by the front end, which owns the callbacks that list and start
  sessions.
  """

  @behaviour Lemieux.Conversation.Command

  alias Lemieux.Conversation

  @impl Lemieux.Conversation.Command
  def spec do
    %{
      guide: %{
        label: "Find a previous session",
        group: "Session",
        intent: :inspect,
        note: "Search this folder first, or include sessions in other workspaces.",
        syntax: "[SESSION | all]",
        example: "all"
      },
      name: "resume",
      description: "find a previous session in this folder or across all folders",
      accepts_arguments?: true,
      action: :resume_status,
      actions: [:resume_status, {:resume_list, :all}, {:resume, "SESSION"}]
    }
  end

  @impl Lemieux.Conversation.Command
  def parse(arguments, conversation) do
    case {String.trim(arguments), conversation} do
      {"", _conversation} ->
        [:resume_status]

      {listing, _conversation} when listing in ["all", "--all"] ->
        [{:resume_list, :all}]

      {_id, %Conversation{busy?: true}} ->
        [{:say, "cancel or wait for this turn before resuming another session"}]

      {id, _conversation} ->
        [{:resume, id}]
    end
  end

  @impl Lemieux.Conversation.Command
  def perform(acc, _host, _effect), do: acc
end
