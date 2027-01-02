defmodule Lemieux.Conversation.Command.MCP do
  @moduledoc """
  `/mcp [list | add PATH | remove NAME | reconnect [NAME]]`: the MCP servers.

  Listing is allowed mid-turn; the three mutations wait, because they change
  the catalog the next request is built from. Each mutation is run through
  the host's `:run` — connecting takes a moment — and the listing is fetched
  by the same work that made the change, so a host that ran it off its draw
  loop does not come back on to make a second call. `nil` rather than `[]`
  for the listing when nothing changed: an empty listing is a fact about
  the servers, and "no listing" is a fact about the change.
  """

  @behaviour Lemieux.Conversation.Command

  alias Lemieux.Conversation
  alias Lemieux.Conversation.Command
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.MCP.Config, as: MCPConfig
  alias Lemieux.Session

  @usage "usage: /mcp [list | add PATH | remove NAME | reconnect [NAME]]"

  @impl Lemieux.Conversation.Command
  def spec do
    %{
      guide: %{
        label: "Manage MCP servers",
        group: "Tools",
        intent: :inspect,
        note: "Manage server connections. Adding from a file changes only this session.",
        syntax: "[list | add PATH | remove NAME | reconnect [NAME]]",
        example: "list"
      },
      name: "mcp",
      description: "list and manage MCP servers",
      accepts_arguments?: true,
      action: :mcp_status,
      actions: [:mcp_status, {:mcp_add, "PATH"}, {:mcp_remove, "NAME"}, {:mcp_reconnect, :all}],
      subcommands: [
        {"add PATH", {:mcp_add, "PATH"}},
        {"remove NAME", {:mcp_remove, "NAME"}},
        {"reconnect [NAME]", {:mcp_reconnect, :all}}
      ]
    }
  end

  @impl Lemieux.Conversation.Command
  def parse("", _conversation), do: [:mcp_status]

  def parse(command, conversation) do
    busy? = match?(%Conversation{busy?: true}, conversation)

    case String.split(String.trim(command), ~r/\s+/, parts: 2, trim: true) do
      [verb | _] when busy? and verb in ["add", "remove", "reconnect"] -> Command.wait()
      ["list"] -> [:mcp_status]
      ["add", path] -> [{:mcp_add, path}]
      ["remove", name] -> [{:mcp_remove, name}]
      ["reconnect"] -> [{:mcp_reconnect, :all}]
      ["reconnect", name] -> [{:mcp_reconnect, name}]
      _other -> [{:say, @usage}]
    end
  end

  # Off the host's draw loop: the listing waits for startup connections to
  # settle, and a `/mcp` typed while a slow server was still connecting froze
  # the screen for as long as the server took. The answer is
  # `{:mcp_listing, statuses}`, which `Lemieux.Conversation.Dispatch.answer/3`
  # hands on as the listing it always was.
  @impl Lemieux.Conversation.Command
  def perform(acc, host, :mcp_status) do
    session = host.session

    Dispatch.run(acc, host, fn -> {:mcp_listing, Session.mcp_status(session, :infinity)} end)
  end

  def perform(acc, host, effect) do
    session = host.session
    change(acc, host, description(effect), fn -> apply_change(session, effect) end)
  end

  defp description({:mcp_add, _path}), do: "add"
  defp description({:mcp_remove, name}), do: "remove #{name}"
  defp description({:mcp_reconnect, target}), do: "reconnect #{target}"

  # An import can replace a server without adding a row. Return names from
  # the very file we applied so the panel can focus a failed connection
  # without rereading the file or passing credentials back to the UI.
  @doc false
  @spec apply_change(session :: pid(), effect :: Conversation.effect()) ::
          :ok | {:ok, [String.t()]} | {:error, term()}
  def apply_change(session, {:mcp_add, path}) do
    with {:ok, servers} <- MCPConfig.read(path),
         :ok <- Session.add_mcp_servers(session, servers, interactive_auth: true) do
      {:ok, Enum.map(servers, &Map.fetch!(&1, "name"))}
    end
  end

  def apply_change(session, {:mcp_remove, name}), do: Session.remove_mcp_server(session, name)
  def apply_change(session, {:mcp_reconnect, target}), do: Session.reconnect_mcp(session, target)

  defp change(acc, host, action, change) do
    session = host.session

    acc
    |> Dispatch.react(host, {:mcp_started, action})
    |> Dispatch.run(host, fn ->
      result =
        case change.() do
          {:ok, _names} -> :ok
          other -> other
        end

      statuses = if result == :ok, do: Session.mcp_status(session)
      {:mcp_result, action, result, statuses}
    end)
  end
end
