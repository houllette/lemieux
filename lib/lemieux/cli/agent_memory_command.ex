defmodule Lemieux.CLI.AgentMemoryCommand do
  @moduledoc false
  alias Lemieux.CLI.{AgentMemory, Config, Options}
  alias Lemieux.Conversation.Command.AgentMemory, as: Command

  @usage "lmx agent-memory enable | disable | list | search QUERY | review | status | prune | show KEY | alias @ID ENTRY_ID NAME | unalias @ID ENTRY_ID | set KEY TEXT [--if-entry ID] [--ttl SECONDS] | forget KEY ENTRY_ID [--json] [--config PATH|none] [-C DIR]"

  @spec run(argv :: [String.t()], opts :: keyword()) :: :ok | {:error, pos_integer()}
  def run(argv, opts) do
    {flags, args, invalid} =
      OptionParser.parse(argv,
        strict: [config: :string, json: :boolean, if_entry: :string, ttl: :integer]
      )

    with [] <- invalid,
         {:ok, action} <- action(args, Keyword.take(flags, [:if_entry, :ttl])),
         {:ok, config} <- Config.from_cli(flags, Options.default_model()),
         state when is_binary(state) <- Options.state_dir(config),
         path = AgentMemory.directory(state, Keyword.get_lazy(opts, :cwd, &File.cwd!/0)),
         {:ok, text} <-
           Command.manage({:project, path}, action, if(flags[:json], do: :json, else: :text)) do
      IO.puts(text)
    else
      nil ->
        fail(
          "project memory needs a personal state directory (set LMX_HOME or choose a config path)",
          2
        )

      {:error, message} ->
        fail(message, 1)

      _invalid ->
        fail(@usage, 2)
    end
  end

  defp action(["enable"], []), do: {:ok, {:agent_memory_configure, "project", true}}
  defp action(["disable"], []), do: {:ok, {:agent_memory_configure, "project", false}}

  defp action(["set", key, text], opts),
    do: {:ok, {:agent_memory_set, "project", key, text, opts[:if_entry], opts[:ttl]}}

  defp action(["search" | [_ | _] = words], []),
    do: {:ok, {:agent_memory_search, "project", Enum.join(words, " ")}}

  defp action(["alias", "@" <> _ = key, id | [_ | _] = words], []),
    do: {:ok, {:agent_memory_alias, "project", key, id, Enum.join(words, " ")}}

  defp action(["unalias", "@" <> _ = key, id], []),
    do: {:ok, {:agent_memory_alias, "project", key, id, nil}}

  defp action(["review"], []), do: {:ok, {:agent_memory_review, "project"}}
  defp action(["list"], []), do: {:ok, {:agent_memory_list, "project"}}
  defp action(["status"], []), do: {:ok, {:agent_memory_status, "project"}}
  defp action(["prune"], []), do: {:ok, {:agent_memory_prune, "project"}}
  defp action(["show", key], []), do: {:ok, {:agent_memory_show, "project", key}}
  defp action(["forget", key, id], []), do: {:ok, {:agent_memory_forget, "project", key, id}}
  defp action(_, _), do: :invalid

  defp fail(message, status) do
    IO.puts(:stderr, "lmx: " <> message)
    {:error, status}
  end
end
