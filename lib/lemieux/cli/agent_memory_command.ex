defmodule Lemieux.CLI.AgentMemoryCommand do
  @moduledoc false
  alias Lemieux.CLI.{AgentMemory, Config, Options}
  alias Lemieux.Conversation.Command.AgentMemory, as: Command

  @usage "lmx agent-memory list | show KEY | forget KEY ENTRY_ID [--config PATH|none] [-C DIR]"

  @spec run(argv :: [String.t()], opts :: keyword()) :: :ok | {:error, pos_integer()}
  def run(argv, opts) do
    {flags, args, invalid} = OptionParser.parse(argv, strict: [config: :string])

    with [] <- invalid,
         {:ok, action} <- action(args),
         {:ok, config} <- Config.from_cli(flags, Options.default_model()),
         state when is_binary(state) <- Options.state_dir(config),
         path = AgentMemory.directory(state, Keyword.get_lazy(opts, :cwd, &File.cwd!/0)),
         {:ok, text} <- Command.manage({:project, path}, action) do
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

  defp action(["list"]), do: {:ok, {:agent_memory_list, "project"}}
  defp action(["show", key]), do: {:ok, {:agent_memory_show, "project", key}}
  defp action(["forget", key, id]), do: {:ok, {:agent_memory_forget, "project", key, id}}
  defp action(_args), do: :invalid

  defp fail(message, status) do
    IO.puts(:stderr, "lmx: " <> message)
    {:error, status}
  end
end
