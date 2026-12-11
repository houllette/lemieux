defmodule Lemieux.Conversation.Command.AgentMemory do
  @moduledoc """
  Inspects and withdraws agent-selected memories without sending a model request.
  The active tool carries the same lifetime ceiling and directory the loop uses.
  The entry ID on a withdrawal protects a correction written since the person
  last inspected the record.
  """
  @behaviour Lemieux.Conversation.Command

  alias Lemieux.CLI.Sanitize
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Extensions.AgentMemory.{Storage, Tool}
  alias Lemieux.Session

  @usage "/agent-memory list session|project · show SCOPE KEY · forget SCOPE KEY ENTRY_ID"

  @impl true
  def spec do
    %{
      name: "agent-memory",
      description: "inspect or forget what the agent saved",
      accepts_arguments?: true,
      action: {:agent_memory_list, "session"},
      actions: [
        {:agent_memory_show, "SCOPE", "KEY"},
        {:agent_memory_forget, "SCOPE", "KEY", "ENTRY_ID"}
      ],
      subcommands: [
        {"list SCOPE", {:agent_memory_list, "session"}},
        {"show SCOPE KEY", {:agent_memory_show, "SCOPE", "KEY"}},
        {"forget SCOPE KEY ENTRY_ID", {:agent_memory_forget, "SCOPE", "KEY", "ENTRY_ID"}}
      ]
    }
  end

  @impl true
  def parse(arguments, _conversation) do
    case String.split(arguments) do
      [] ->
        [{:agent_memory_list, "session"}]

      ["list", scope] when scope in ~w(session project) ->
        [{:agent_memory_list, scope}]

      ["show", scope, key] when scope in ~w(session project) ->
        [{:agent_memory_show, scope, key}]

      ["forget", scope, key, id] when scope in ~w(session project) ->
        [{:agent_memory_forget, scope, key, id}]

      _ ->
        [{:say, @usage}]
    end
  end

  @impl true
  def perform(acc, %Dispatch{session: nil} = host, _action),
    do: Dispatch.say(acc, host, "No session is running.")

  def perform(acc, host, action) do
    Dispatch.run(acc, host, fn ->
      tool = Enum.find(Session.tools(host.session), &is_struct(&1, Tool))

      result =
        case {elem(action, 1), tool} do
          {"session", %{mode: mode}} when mode in [:session, :project] ->
            manage({:session, host.session}, action)

          {"project", %{mode: :project, directory: path}} ->
            manage({:project, path}, action)

          _ ->
            {:error, "This session does not have access to that memory scope."}
        end

      {_status, text} = result
      {:said, text}
    end)
  end

  @doc "Performs an operator action against an already resolved target. Also used by the headless CLI."
  @spec manage(target :: Storage.target(), action :: tuple()) :: {:ok | :error, String.t()}
  def manage(target, action) do
    case operation(target, action) do
      {:error, :unsupported_platform} ->
        {:error, "Project memory needs macOS or Linux. On Windows, use lmx under WSL2."}

      {:error, :conflict} ->
        {:error, "The saved entry changed. List it again before forgetting."}

      {:error, :not_found} ->
        {:error, "No matching saved entry."}

      {:error, reason} ->
        {:error, "Memory unavailable (#{Sanitize.visible(inspect(reason))})."}

      result ->
        result
    end
  end

  defp operation(target, {:agent_memory_list, scope}) do
    with {:ok, rows} <- Storage.list(target) do
      case rows do
        [] -> {:ok, "No saved #{scope} memories."}
        rows -> {:ok, Enum.map_join(rows, "\n", &reference/1)}
      end
    end
  end

  defp operation(target, {:agent_memory_show, _scope, key}) do
    with {:ok, row} <- Storage.recall(target, key) do
      {:ok, reference(row) <> "\n" <> Sanitize.visible(row["excerpt"])}
    end
  end

  defp operation(target, {:agent_memory_forget, scope, key, id}) do
    with :ok <- Storage.forget(target, key, id),
         do: {:ok, "Forgot #{scope} memory #{Sanitize.visible(key)}."}
  end

  defp reference(row) do
    "#{Sanitize.visible(row["key"])} · session #{Sanitize.visible(row["session_id"])} · entry #{Sanitize.visible(row["entry_id"])}"
  end
end
