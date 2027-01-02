defmodule Lemieux.Conversation.Command.Tools do
  @moduledoc """
  `/tools [list | enable NAME... | disable NAME...]`: the tool catalog.

  The TUI presents the bare command as a native switch tray. Explicit actions
  remain available to other hosts and older workflows; they use the same session
  API and policy as the tray.

  Listing is allowed mid-turn; enabling and disabling wait, because they
  change what the next request offers. Both mutations are atomic in the
  session — an unknown name leaves the set unchanged and is reported — and
  the host is told its catalog is stale rather than handed a fresh one, for
  a host that keeps none.
  """

  @behaviour Lemieux.Conversation.Command

  alias Lemieux.Conversation
  alias Lemieux.Conversation.Command
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Session

  @usage "usage: /tools [list | enable NAME... | disable NAME...]"

  @impl Lemieux.Conversation.Command
  def spec do
    %{
      guide: %{
        label: "Manage session tools",
        group: "Tools",
        intent: :inspect,
        note: "Inspect local and MCP tools. Changes apply to future requests in this session.",
        syntax: "[list | enable NAME… | disable NAME…]",
        example: "list"
      },
      name: "tools",
      description: "manage session tools",
      accepts_arguments?: true,
      action: :tools_status,
      actions: [:tools_status, {:enable_tools, ["NAME"]}, {:disable_tools, ["NAME"]}],
      subcommands: [
        {"enable NAME...", {:enable_tools, ["NAME"]}},
        {"disable NAME...", {:disable_tools, ["NAME"]}}
      ]
    }
  end

  @impl Lemieux.Conversation.Command
  def parse("", _conversation), do: [:tools_status]

  def parse(command, conversation) do
    busy? = match?(%Conversation{busy?: true}, conversation)

    case String.split(String.trim(command), ~r/\s+/, trim: true) do
      [verb | _] when busy? and verb in ["enable", "disable"] -> Command.wait()
      ["list"] -> [:tools_status]
      ["enable" | names] when names != [] -> [{:enable_tools, names}]
      ["disable" | names] when names != [] -> [{:disable_tools, names}]
      _other -> [{:say, @usage}]
    end
  end

  @impl Lemieux.Conversation.Command
  def perform(acc, host, :tools_status) do
    statuses = Session.tool_status(host.session)

    acc
    |> Dispatch.react(host, {:tool_statuses, statuses})
    |> Dispatch.fold(host, {:tools_status, statuses})
  end

  def perform(acc, host, {:enable_tools, names}),
    do: access(acc, host, Session.enable_tools(host.session, names))

  def perform(acc, host, {:disable_tools, names}),
    do: access(acc, host, Session.disable_tools(host.session, names))

  defp access(acc, host, {:ok, _names}), do: Dispatch.react(acc, host, :tools_changed)

  defp access(acc, host, {:error, reason}),
    do: Dispatch.say(acc, host, "could not change tools: #{Conversation.describe(reason)}")
end
