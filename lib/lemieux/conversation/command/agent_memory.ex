defmodule Lemieux.Conversation.Command.AgentMemory do
  @moduledoc """
  Manages cited decisions without sending a model request.
  The active tool carries the same lifetime ceiling and directory the loop uses.
  The entry ID on a withdrawal protects a correction written since the person
  last inspected the record.
  """
  @behaviour Lemieux.Conversation.Command

  alias Lemieux.CLI.Sanitize
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Extensions.AgentMemory.{Storage, Tool}
  alias Lemieux.Memory
  alias Lemieux.Session

  @usage "/agent-memory list session|project · search SCOPE QUERY · review project · show SCOPE KEY · set SCOPE KEY TEXT · replace SCOPE KEY ENTRY_ID TEXT · forget SCOPE KEY ENTRY_ID · status SCOPE · prune SCOPE"

  @impl true
  def spec do
    %{
      name: "agent-memory",
      description: "search, inspect, set, correct or forget saved decisions",
      accepts_arguments?: true,
      action: {:agent_memory_list, "session"},
      actions: [
        {:agent_memory_search, "SCOPE", "QUERY"},
        {:agent_memory_review, "project"},
        {:agent_memory_status, "SCOPE"},
        {:agent_memory_prune, "SCOPE"},
        {:agent_memory_set, "SCOPE", "KEY", "TEXT", nil, nil},
        {:agent_memory_show, "SCOPE", "KEY"},
        {:agent_memory_forget, "SCOPE", "KEY", "ENTRY_ID"}
      ],
      subcommands: [
        {"list SCOPE", {:agent_memory_list, "session"}},
        {"search SCOPE QUERY", {:agent_memory_search, "SCOPE", "QUERY"}},
        {"review project", {:agent_memory_review, "project"}},
        {"show SCOPE KEY", {:agent_memory_show, "SCOPE", "KEY"}},
        {"status SCOPE", {:agent_memory_status, "SCOPE"}},
        {"prune SCOPE", {:agent_memory_prune, "SCOPE"}},
        {"set SCOPE KEY TEXT", {:agent_memory_set, "SCOPE", "KEY", "TEXT", nil, nil}},
        {"replace SCOPE KEY ENTRY_ID TEXT",
         {:agent_memory_set, "SCOPE", "KEY", "TEXT", "ENTRY_ID", nil}},
        {"forget SCOPE KEY ENTRY_ID", {:agent_memory_forget, "SCOPE", "KEY", "ENTRY_ID"}}
      ]
    }
  end

  @impl true
  def parse(arguments, _conversation) do
    parse_words(String.split(arguments), String.trim(arguments))
  end

  defp parse_words([], _), do: [{:agent_memory_list, "session"}]

  defp parse_words(["list", scope], _) when scope in ~w(session project),
    do: [{:agent_memory_list, scope}]

  defp parse_words(["search", scope | [_ | _] = words], _) when scope in ~w(session project),
    do: [{:agent_memory_search, scope, Enum.join(words, " ")}]

  defp parse_words(["review", "project"], _), do: [{:agent_memory_review, "project"}]

  defp parse_words(["status", scope], _) when scope in ~w(session project),
    do: [{:agent_memory_status, scope}]

  defp parse_words(["prune", scope], _) when scope in ~w(session project),
    do: [{:agent_memory_prune, scope}]

  defp parse_words(["show", scope, key], _) when scope in ~w(session project),
    do: [{:agent_memory_show, scope, key}]

  defp parse_words(["forget", scope, key, id], _) when scope in ~w(session project),
    do: [{:agent_memory_forget, scope, key, id}]

  defp parse_words(["set", scope, key, _ | _], input) when scope in ~w(session project) do
    [_, _, _, text] = String.split(input, ~r/\s+/, parts: 4)
    [{:agent_memory_set, scope, key, text, nil, nil}]
  end

  defp parse_words(["replace", scope, key, id, _ | _], input) when scope in ~w(session project) do
    [_, _, _, _, text] = String.split(input, ~r/\s+/, parts: 5)
    [{:agent_memory_set, scope, key, text, id, nil}]
  end

  defp parse_words(_, _), do: [{:say, @usage}]

  @impl true
  def perform(acc, %Dispatch{session: nil} = host, _action),
    do: Dispatch.say(acc, host, "No session is running.")

  def perform(acc, host, action) do
    Dispatch.run(acc, host, fn ->
      tool = Enum.find(Session.tools(host.session), &is_struct(&1, Tool))

      result =
        case {elem(action, 1), tool} do
          {_, %{access: :read_only}}
          when elem(action, 0) in [:agent_memory_set, :agent_memory_forget, :agent_memory_prune] ->
            {:error, "Memory is read-only."}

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
  @spec manage(target :: Storage.target(), action :: tuple(), format :: :text | :json) ::
          {:ok | :error, String.t()}
  def manage(target, action, format \\ :text) do
    case operation(target, action) do
      {:error, :unsupported_platform} ->
        {:error, "Project memory needs macOS or Linux. On Windows, use lmx under WSL2."}

      {:error, :conflict} ->
        {:error, "The saved entry changed. List it again before making a change."}

      {:error, :not_found} ->
        {:error, "No matching saved entry."}

      {:error, :capacity} ->
        {:error, "Memory is full. Check status, then prune expired and withdrawn records."}

      {:error, reason} ->
        {:error, "Memory unavailable (#{Sanitize.visible(inspect(reason))})."}

      {:ok, data} when format == :json ->
        {:ok, data |> JSON.encode!() |> Sanitize.json()}

      {:ok, data} ->
        {:ok, render_action(data, action)}
    end
  end

  defp operation(target, {:agent_memory_list, _scope}) do
    with {:ok, rows} <- Storage.list(target),
         do: {:ok, Enum.map(rows, &Map.delete(&1, "excerpt"))}
  end

  defp operation(target, {:agent_memory_search, scope, query}) do
    with {:ok, rows} <-
           Memory.search(Memory.local(target, scope, :read_only), query,
             limit: 8,
             timeout_ms: 1000
           ),
         do: {:ok, Enum.map(rows, &Map.delete(&1, "scope"))}
  end

  defp operation(target, {:agent_memory_review, scope}) do
    grant = Memory.local(target, scope, :read_only)

    with {:ok, proposals} <- Memory.Review.propose(grant) do
      # These are candidates for a person to compare. Never send a
      # suggested withdrawal to the model or apply it on their behalf.
      rows =
        for %{kind: kind, retire: old, keep: new} <- proposals do
          %{
            "reason" => Atom.to_string(kind),
            "records" => Enum.map([old, new], &Map.delete(&1, "scope"))
          }
        end

      {:ok, rows}
    end
  end

  defp operation(target, {:agent_memory_show, _, key}), do: Storage.recall(target, key)

  defp operation(target, {:agent_memory_set, _, key, text, id, ttl}) do
    with {:ok, row} <- Storage.set(target, key, text, id, ttl),
         do: {:ok, Map.delete(row, "excerpt")}
  end

  defp operation(target, {:agent_memory_status, _}), do: Storage.status(target)

  defp operation(target, {:agent_memory_prune, _}) do
    with :ok <- Storage.prune(target), do: Storage.status(target)
  end

  defp operation(target, {:agent_memory_forget, _, key, id}) do
    with :ok <- Storage.forget(target, key, id), do: {:ok, %{"forgotten" => key}}
  end

  defp render_action([], {:agent_memory_search, _, _}), do: "No matching memories."

  defp render_action([], {:agent_memory_review, _}),
    do: "No duplicates or version conflicts found."

  defp render_action(data, action), do: render(data, elem(action, 1))

  defp render([%{"records" => _} | _] = groups, scope) do
    Enum.map_join(groups, "\n\n", fn group ->
      "Possible " <> group["reason"] <> "\n" <> render(group["records"], scope)
    end)
  end

  defp render([%{"excerpt" => _} | _] = rows, scope),
    do: Enum.map_join(rows, "\n\n", &render(&1, scope))

  defp render([], scope), do: "No saved #{scope} memories."
  defp render(rows, _) when is_list(rows), do: Enum.map_join(rows, "\n", &reference/1)

  defp render(%{"forgotten" => key}, scope),
    do: "Forgot #{scope} memory #{Sanitize.visible(key)}."

  defp render(%{"active" => _} = counts, _),
    do: counts |> Enum.sort() |> Enum.map_join(" · ", fn {name, n} -> "#{name} #{n}" end)

  defp render(%{"excerpt" => text} = row, _), do: reference(row) <> "\n" <> Sanitize.visible(text)
  defp render(row, _), do: "Saved " <> reference(row)

  defp reference(row) do
    source = if row["origin"] == "operator", do: "operator", else: "session #{row["session_id"]}"
    path = if row["path"], do: " · #{row["path"]}", else: ""
    expiry = if row["expires_at"], do: " · expires #{row["expires_at"]}", else: ""
    Sanitize.visible("#{row["key"]} · #{source} · entry #{row["entry_id"]}#{path}#{expiry}")
  end
end
