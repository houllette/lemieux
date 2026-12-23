defmodule Lemieux.CLI.AgentMemoryCommand do
  @moduledoc false
  alias Lemieux.CLI.{AgentMemory, Config, Options, ProjectMemory}
  alias Lemieux.CLI.ProjectMemory.Encoder
  alias Lemieux.Conversation.Command.AgentMemory, as: Command
  alias Lemieux.Embeddings

  @usage "lmx agent-memory enable | disable | list | search QUERY [--memory-embedder MODEL | --no-memory-search] | review | status | reindex | prune | show KEY | alias @ID ENTRY_ID NAME | unalias @ID ENTRY_ID | set KEY TEXT [--if-entry ID] [--ttl SECONDS] | forget KEY ENTRY_ID [--json] [--config PATH|none] [-C DIR]"

  @doc "Runs the command-line controls for agent memory."
  @spec run(argv :: [String.t()], opts :: keyword()) :: :ok | {:error, pos_integer()}
  def run(argv, opts) do
    {flags, args, invalid} =
      OptionParser.parse(argv,
        strict: [
          config: :string,
          json: :boolean,
          if_entry: :string,
          ttl: :integer,
          memory_search: :boolean,
          memory_embedder: :string
        ]
      )

    with [] <- invalid,
         {:ok, action} <- action(args, Keyword.take(flags, [:if_entry, :ttl])),
         :ok <- Encoder.flags(flags),
         {:ok, action} <- encoder(action, flags[:memory_embedder]),
         {:ok, config} <- Config.from_cli(flags, Options.default_model()),
         :ok <- check_config(action, config),
         state when is_binary(state) <- Options.state_dir(config),
         path = AgentMemory.directory(state, Keyword.get_lazy(opts, :cwd, &File.cwd!/0)),
         action = configured(action, config, flags, path, opts),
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

  # A person must always be able to withdraw consent, inspect stored
  # sources or forget them even if their interactive default has changed.
  defp check_config({:agent_memory_configure, _, true}, config) do
    if AgentMemory.enrollment_allowed?(config) do
      :ok
    else
      {:error,
       "Project enrollment needs the default interactive memory settings. Check agent_memory, system and disabled_extensions in your config."}
    end
  end

  defp check_config(_, _), do: :ok

  defp configured(action, config, flags, path, opts)
       when elem(action, 0) in [:agent_memory_search, :agent_memory_status, :agent_memory_reindex] do
    with %{} <- Config.get(config, "memory_search"),
         {:ok, policy} <- ProjectMemory.enrollment(path),
         %Encoder{} = encoder <- Encoder.resolve(config, flags, policy, opts) do
      Command.configured(action, encoder, :operator)
    else
      _ -> action
    end
  end

  defp configured(action, _, _, _, _), do: action

  defp encoder(action, nil), do: {:ok, action}

  defp encoder({:agent_memory_search, scope, query}, name) do
    if Embeddings.valid_local_model?(name) do
      opts = [embedder: Embeddings.local(name), timeout_ms: 10_000]
      {:ok, {:agent_memory_search, scope, query, opts}}
    else
      :invalid
    end
  end

  defp encoder(_, _), do: :invalid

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
  defp action(["reindex"], []), do: {:ok, {:agent_memory_reindex, "project"}}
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
