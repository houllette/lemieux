defmodule Lemieux.Conversation.Command.AgentMemory do
  @moduledoc """
  Manages cited decisions without sending a model request.
  The active tool carries the same lifetime ceiling and directory the loop uses.
  The entry ID on a withdrawal protects a correction written since the person
  last inspected the record.
  """
  @behaviour Lemieux.Conversation.Command

  alias Lemieux.CLI.{ProjectMemory, Sanitize}

  alias Lemieux.CLI.ProjectMemory.{
    Encoder,
    Explanation,
    Index,
    Indexer,
    Ranking,
    Snapshot,
    Status
  }

  alias Lemieux.CLI.ProjectMemory.Search, as: ProjectSearch
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Extensions.AgentMemory.{Receipt, Storage, Tool}
  alias Lemieux.Memory
  alias Lemieux.Memory.Search
  alias Lemieux.Session

  @usage "/agent-memory enable · disable · why · suggestion · reindex [cancel] · list session|project · search SCOPE QUERY · review project · alias project @ID ENTRY_ID NAME · unalias project @ID ENTRY_ID · show SCOPE KEY · set SCOPE KEY TEXT · replace SCOPE KEY ENTRY_ID TEXT · forget SCOPE KEY ENTRY_ID · status SCOPE · prune SCOPE"

  @impl true
  def spec do
    %{
      guide: %{
        label: "Explore cited decisions",
        group: "Memory",
        intent: :choose,
        note: "Inspect cited decisions and recall settings for this session or project.",
        syntax: "[list SCOPE | search SCOPE TEXT | why | enable | disable]",
        example: "list session"
      },
      name: "agent-memory",
      description: "inspect memory, enable project recall or correct a decision",
      accepts_arguments?: true,
      action: {:agent_memory_list, "session"},
      actions: [
        {:agent_memory_configure, "project", true},
        {:agent_memory_why, "session"},
        {:agent_memory_suggestion, "project"},
        {:agent_memory_search, "SCOPE", "QUERY"},
        {:agent_memory_review, "project"},
        {:agent_memory_alias, "project", "@ID", "ENTRY_ID", "NAME"},
        {:agent_memory_status, "SCOPE"},
        {:agent_memory_reindex, "project", :reindex},
        {:agent_memory_prune, "SCOPE"},
        {:agent_memory_set, "SCOPE", "KEY", "TEXT", nil, nil},
        {:agent_memory_show, "SCOPE", "KEY"},
        {:agent_memory_forget, "SCOPE", "KEY", "ENTRY_ID"}
      ],
      subcommands: [
        {"enable", {:agent_memory_configure, "project", true}},
        {"disable", {:agent_memory_configure, "project", false}},
        {"why", {:agent_memory_why, "session"}},
        {"suggestion", {:agent_memory_suggestion, "project"}},
        {"list SCOPE", {:agent_memory_list, "session"}},
        {"search SCOPE QUERY", {:agent_memory_search, "SCOPE", "QUERY"}},
        {"alias project @ID ENTRY_ID NAME",
         {:agent_memory_alias, "project", "@ID", "ENTRY_ID", "NAME"}},
        {"unalias project @ID ENTRY_ID",
         {:agent_memory_alias, "project", "@ID", "ENTRY_ID", nil}},
        {"review project", {:agent_memory_review, "project"}},
        {"show SCOPE KEY", {:agent_memory_show, "SCOPE", "KEY"}},
        {"status SCOPE", {:agent_memory_status, "SCOPE"}},
        {"reindex", {:agent_memory_reindex, "project", :reindex}},
        {"reindex cancel", {:agent_memory_reindex, "project", :cancel}},
        {"prune SCOPE", {:agent_memory_prune, "SCOPE"}},
        {"set SCOPE KEY TEXT", {:agent_memory_set, "SCOPE", "KEY", "TEXT", nil, nil}},
        {"replace SCOPE KEY ENTRY_ID TEXT",
         {:agent_memory_set, "SCOPE", "KEY", "TEXT", "ENTRY_ID", nil}},
        {"forget SCOPE KEY ENTRY_ID", {:agent_memory_forget, "SCOPE", "KEY", "ENTRY_ID"}}
      ]
    }
  end

  # Enter accepts the highlighted choice. Never offer a mutation or
  # interpolate a saved value into the composer. Require a prefix before
  # offering even a local rebuild or revealing an excerpt.
  @inspect ["status project", "status session", "why"]
  @commands @inspect ++
              [
                "reindex",
                "reindex cancel",
                "suggestion",
                "review project",
                "list project",
                "list session"
              ]
  @impl true
  def completions("", _), do: @inspect
  def completions(typed, _), do: Enum.filter(@commands, &String.starts_with?(&1, typed))

  @impl true
  def parse(arguments, _conversation) do
    parse_words(String.split(arguments), String.trim(arguments))
  end

  defp parse_words(["enable"], _), do: [{:agent_memory_configure, "project", true}]
  defp parse_words(["disable"], _), do: [{:agent_memory_configure, "project", false}]
  defp parse_words(["reindex"], _), do: [{:agent_memory_reindex, "project", :reindex}]
  defp parse_words(["reindex", "cancel"], _), do: [{:agent_memory_reindex, "project", :cancel}]
  defp parse_words(["suggestion"], _), do: [{:agent_memory_suggestion, "project"}]
  defp parse_words(["why"], _), do: [{:agent_memory_why, "session"}]
  defp parse_words([], _), do: [{:agent_memory_list, "session"}]

  defp parse_words(["list", scope], _) when scope in ~w(session project),
    do: [{:agent_memory_list, scope}]

  defp parse_words(["search", scope | [_ | _] = words], _) when scope in ~w(session project),
    do: [{:agent_memory_search, scope, Enum.join(words, " ")}]

  defp parse_words(["alias", "project", "@" <> _ = key, id | [_ | _] = words], _),
    do: [{:agent_memory_alias, "project", key, id, Enum.join(words, " ")}]

  defp parse_words(["unalias", "project", "@" <> _ = key, id], _),
    do: [{:agent_memory_alias, "project", key, id, nil}]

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
    acc =
      if action == {:agent_memory_reindex, "project", :reindex},
        do:
          Dispatch.say(acc, host, "Requesting rebuild. Stop with /agent-memory reindex cancel."),
        else: acc

    Dispatch.run(acc, host, fn ->
      tool = Enum.find(Session.tools(host.session), &is_struct(&1, Tool))

      action = search_options(action, tool, host.session)

      result =
        case {elem(action, 1), tool} do
          {_, %{access: :read_only}}
          when elem(action, 0) in [
                 :agent_memory_configure,
                 :agent_memory_reindex,
                 :agent_memory_alias,
                 :agent_memory_set,
                 :agent_memory_forget,
                 :agent_memory_prune
               ] ->
            {:error, "Memory is read-only."}

          {"session", %{mode: mode}} when mode in [:session, :project] ->
            manage({:session, host.session}, action)

          {"project", %{controls: %{directory: path}}}
          when elem(action, 0) in [:agent_memory_configure, :agent_memory_status] ->
            manage({:project, path}, action)

          {"project", _} when elem(action, 0) == :agent_memory_configure ->
            {:error, "This session does not have access to project memory settings."}

          {"project", %{controls: %{policy: policy}}} ->
            enrolled(policy, action)

          {"project", %{mode: :project, directory: path}} ->
            manage({:project, path}, action)

          _ ->
            {:error, "This session does not have access to that memory scope."}
        end

      notify_indexer(result, action, tool, host.session)

      {_status, text} = result
      {:said, guidance(tool, action, text)}
    end)
  end

  defp notify_indexer({:ok, _}, action, %Tool{controls: %{runtime: runtime}}, session)
       when elem(action, 1) == "project" and
              elem(action, 0) in [
                :agent_memory_alias,
                :agent_memory_set,
                :agent_memory_forget,
                :agent_memory_prune
              ],
       do: Indexer.changed(runtime, session)

  defp notify_indexer(_, _, _, _), do: :ok

  @doc false
  @spec configured(action :: tuple(), encoder :: Encoder.t(), caller :: :interactive | :operator) ::
          tuple()
  def configured({:agent_memory_search, "project", text}, encoder, caller),
    do: {:agent_memory_search, "project", text, [encoder: encoder, caller: caller]}

  def configured({:agent_memory_status, "project"}, encoder, _),
    do: {:agent_memory_status, "project", encoder}

  def configured({:agent_memory_reindex, "project"}, encoder, :operator),
    do: {:agent_memory_reindex, "project", encoder}

  def configured(action, _, _), do: action

  defp search_options(
         {:agent_memory_suggestion, "project"},
         %Tool{controls: %{encoder: %Encoder{} = encoder}},
         session
       ),
       do: {:agent_memory_suggestion, "project", %{encoder | session: session}}

  defp search_options(
         {:agent_memory_reindex, "project", verb},
         %Tool{controls: %{runtime: runtime}},
         session
       ),
       do: {:agent_memory_reindex, "project", verb, runtime, session}

  defp search_options({:agent_memory_reindex, "project", _}, _, _),
    do: {:agent_memory_reindex, "project"}

  defp search_options(action, %Tool{controls: %{encoder: encoder}}, session),
    do: configured(action, %{encoder | session: session}, :interactive)

  defp search_options({:agent_memory_status, "project"}, %Tool{search: opts}, _),
    do: {:agent_memory_status, "project", opts[:embedder]}

  defp search_options({:agent_memory_search, scope, query} = action, %Tool{search: opts}, _) do
    if opts[:embedder],
      do: {:agent_memory_search, scope, query, Keyword.take(opts, [:timeout_ms, :embedder])},
      else: action
  end

  defp search_options(action, _, _), do: action

  defp enrolled(policy, action) do
    with true <- ProjectMemory.current?(policy),
         result = session_operation(policy, action),
         true <- ProjectMemory.current?(policy) do
      report(result, action, :text)
    else
      false ->
        {:error, "Project memory disabled for this session. Check /agent-memory status project."}
    end
  end

  defp session_operation(policy, action)
       when elem(action, 0) in [
              :agent_memory_set,
              :agent_memory_forget,
              :agent_memory_show,
              :agent_memory_alias
            ],
       do: ProjectMemory.edit_current(policy, action)

  defp session_operation(policy, action) do
    operation({:project, policy.directory}, action)
  end

  defp guidance(%{controls: %{policy: policy}}, {:agent_memory_list, "session"}, text) do
    if ProjectMemory.current?(policy),
      do: text <> "\nProject memory enabled. /agent-memory list project · why · disable",
      else: text <> "\nProject memory disabled for this session."
  end

  defp guidance(
         %{controls: %{enabled: false, directory: path}, access: :read_write},
         {:agent_memory_list, "session"},
         text
       ) do
    case ProjectMemory.enrollment(path) do
      {:ok, _} ->
        text <>
          "\nProject memory enabled for new interactive sessions. /agent-memory disable to stop."

      :off ->
        text <>
          "\nUse /agent-memory enable to save explicit decisions and successful check summaries locally. New interactive sessions can send matching evidence to the configured model."

      _ ->
        text <> "\nCheck /agent-memory status project."
    end
  end

  defp guidance(_, _, text), do: text

  @doc "Performs an operator action against an already resolved target. Also used by the headless CLI."
  @spec manage(target :: Storage.target(), action :: tuple(), format :: :text | :json) ::
          {:ok | :error, String.t()}
  def manage(target, action, format \\ :text) do
    report(operation(target, action), action, format)
  end

  defp report(result, action, format) do
    case result do
      {:error, reason} ->
        {:error, failure(reason)}

      {:ok, data, reason} ->
        report_search(data, reason, action, format)

      {:ok, data} when format == :json ->
        {:ok, data |> JSON.encode!() |> Sanitize.json()}

      {:ok, data} ->
        {:ok, render_action(data, action)}
    end
  end

  defp report_search(rows, reason, action, format) do
    notice = if reason, do: "Using word search (#{reason})."

    if format == :json do
      if notice, do: IO.puts(:stderr, "lmx: " <> notice)
      {:ok, rows |> JSON.encode!() |> Sanitize.json()}
    else
      {:ok, Enum.join(List.wrap(notice) ++ [render_action(rows, action)], "\n")}
    end
  end

  defp failure(:no_suggestion),
    do: "No current suggestion. Use /agent-memory search project QUERY."

  defp failure(:no_encoder),
    do: "Reindex needs an enrolled workspace and a configured local model. Check status."

  defp failure(:indexing), do: "A rebuild is already running. Check status."
  defp failure(:cancelled), do: "Rebuild cancelled. Check status for the last complete index."
  defp failure(:not_running), do: "No manual rebuild is running in this session."

  defp failure(:rebuild_stale),
    do: "Sources or permissions changed. Check status before retrying."

  defp failure(:rebuild_failed),
    do: "Could not rebuild the index. Check the local model and project access."

  defp failure(:unsupported_platform),
    do: "Project memory needs macOS or Linux. On Windows, use lmx under WSL2."

  defp failure(reason) when reason in [:conflict, :stale],
    do: "The saved entry changed. List it again before making a change."

  defp failure(:invalid_correction),
    do: "A correction needs nonblank text of at most 512 UTF-8 bytes."

  defp failure(:immutable_outcome),
    do: "Test results preserve the original evidence. Use forget to withdraw a result."

  defp failure(:history_ttl),
    do: "A TTL applies only to named keys. Use forget to withdraw a history entry."

  defp failure(:not_found), do: "No matching saved entry."

  defp failure(:capacity),
    do: "Memory is full. Check status, then prune expired and withdrawn records."

  defp failure(reason)
       when reason in [
              :invalid_alias,
              :invalid_key,
              :invalid_source,
              :invalid_query,
              :invalid_ttl,
              :busy,
              :unauthorized,
              :timeout,
              :invalid_project_memory,
              :invalid_episode_journal,
              :invalid_document,
              :expired,
              :withdrawn
            ],
       do: "Memory unavailable (#{reason})."

  defp failure(_), do: "Memory unavailable. Check access and try again."

  defp operation(
         {:project, dir},
         {:agent_memory_reindex, _, %Encoder{policy: %{directory: dir}} = encoder}
       ) do
    reindexed(Index.reindex(encoder))
  end

  defp operation({:project, _}, {:agent_memory_reindex, _, verb, runtime, session}),
    do: reindexed(Indexer.repair(runtime, session, verb))

  defp operation(_, {:agent_memory_reindex, _}), do: {:error, :no_encoder}

  defp operation({:project, dir}, {:agent_memory_configure, _, enable}),
    do: ProjectMemory.configure(dir, enable)

  defp operation({:session, session}, {:agent_memory_why, _}),
    do: {:ok, Explanation.report(Receipt.latest(Session.snapshot(session).entries))}

  defp operation(
         {:project, dir},
         {:agent_memory_suggestion, _,
          %Encoder{policy: %{directory: dir}, session: session} = encoder}
       ) do
    case Receipt.latest(Session.snapshot(session).entries) do
      %{"delivered" => false, "semantic" => "proposed", "proposal_sha256" => digest}
      when is_binary(digest) ->
        Snapshot.suggestion(encoder, digest)

      _ ->
        {:error, :no_suggestion}
    end
  end

  defp operation(_, {:agent_memory_suggestion, _}), do: {:error, :no_suggestion}

  defp operation({:project, dir}, {:agent_memory_alias, _, "@" <> _ = key, _, _} = action),
    do: ProjectMemory.manage(dir, key, action)

  defp operation({:project, dir}, {:agent_memory_show, _, "@" <> _ = key} = action),
    do: ProjectMemory.manage(dir, key, action)

  defp operation({:project, dir}, {:agent_memory_set, _, "@" <> _ = key, _, _, _} = action),
    do: ProjectMemory.manage(dir, key, action)

  defp operation({:project, dir}, {:agent_memory_forget, _, "@" <> _ = key, _} = action),
    do: ProjectMemory.manage(dir, key, action)

  defp operation({:project, dir} = target, {:agent_memory_list, _}) do
    with {:ok, rows} <- Storage.list(target),
         {:ok, history} <- ProjectMemory.list(dir),
         do: {:ok, Enum.map(rows, &Map.delete(&1, "excerpt")) ++ history}
  end

  defp operation(target, {:agent_memory_list, _scope}) do
    with {:ok, rows} <- Storage.list(target),
         do: {:ok, Enum.map(rows, &Map.delete(&1, "excerpt"))}
  end

  defp operation(target, {:agent_memory_search, scope, query}),
    do: operation(target, {:agent_memory_search, scope, query, [timeout_ms: 1000]})

  defp operation(
         {:project, dir},
         {:agent_memory_search, _, query, [encoder: encoder, caller: caller]}
       )
       when encoder.policy.directory == dir,
       do: ProjectSearch.project(encoder, query, caller)

  defp operation(target, {:agent_memory_search, scope, query, opts}) do
    with {:ok, history} <- history_search(target, query, opts),
         {:ok, rows} <-
           Search.explicit(
             Memory.local(target, scope, :read_only),
             query,
             Keyword.put(opts, :limit, 8)
           ) do
      keys = Enum.map(rows, &Map.delete(&1, "scope"))
      {:ok, join_matches(keys, history)}
    end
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

  defp operation({:project, _} = target, {:agent_memory_status, scope}),
    do: operation(target, {:agent_memory_status, scope, nil})

  defp operation({:project, dir} = target, {:agent_memory_status, _, encoder}) do
    with {:ok, counts} <- Storage.status(target),
         {:ok, history} <- ProjectMemory.counts(dir) do
      search = Status.report(encoder, history["enabled"])
      {:ok, Map.put(Map.merge(counts, history), "memory_search", search)}
    end
  end

  defp operation(target, {:agent_memory_status, _}), do: Storage.status(target)

  defp operation({:project, dir} = target, {:agent_memory_prune, scope}) do
    with :ok <- ProjectMemory.prune(dir),
         :ok <- Storage.prune(target),
         do: operation(target, {:agent_memory_status, scope})
  end

  defp operation(target, {:agent_memory_prune, _}) do
    with :ok <- Storage.prune(target), do: Storage.status(target)
  end

  defp operation(target, {:agent_memory_forget, _, key, id}) do
    with :ok <- Storage.forget(target, key, id), do: {:ok, %{"forgotten" => key}}
  end

  defp reindexed({:ok, %{count: count}}), do: {:ok, %{"reindexed" => count}}

  defp reindexed({:error, reason})
       when reason in [:indexing, :cancelled, :not_running, :no_encoder], do: {:error, reason}

  defp reindexed({:error, reason}) when reason in [:stale, :disabled, :unauthorized],
    do: {:error, :rebuild_stale}

  defp reindexed({:error, _}), do: {:error, :rebuild_failed}

  # Two stores can point to the same approved span. Keep the first
  # route (including a literal key) and take the limit only after
  # deduplication. Identical text from different originals stays distinct.
  defp join_matches(keys, []), do: Enum.take(keys, 8)

  defp join_matches(keys, history) do
    keys |> merge_matches(history) |> Enum.uniq_by(&Ranking.source/1) |> Enum.take(8)
  end

  defp merge_matches([], other), do: other
  defp merge_matches([row | rest], other), do: [row | merge_matches(other, rest)]

  defp history_search({:project, dir}, query, opts), do: ProjectMemory.search(dir, query, opts)
  defp history_search(_, _, _), do: {:ok, []}

  defp render_action(row, {:agent_memory_suggestion, _, _}) do
    action = if row["episode_revision"], do: " · alias project @ID ENTRY_ID NAME", else: ""

    "Local suggestion · no evidence added\n" <>
      render(row, "project") <>
      "\n/agent-memory show project KEY" <>
      action <> " · replace project KEY ENTRY_ID TEXT · forget project KEY ENTRY_ID"
  end

  defp render_action(%{"why" => why}, _), do: Sanitize.visible(why)

  defp render_action(%{"enabled" => true, "scope" => scope}, {:agent_memory_configure, _, _}),
    do:
      "Project memory enabled · #{String.slice(scope, 0, 12)}. New interactive sessions save explicit project decisions and successful check summaries locally. Matching evidence and existing project keys can reach the configured model. If you set memory_search, the local encoder can also receive readable decisions and search queries. Auto mode includes eligible interactive prompts. Inspect with /agent-memory list project."

  defp render_action(%{"index_cleanup" => "failed"}, {:agent_memory_configure, _, _}),
    do:
      "Project memory disabled. Could not remove the private vector index. Check permissions and retry disable."

  defp render_action(%{"enabled" => false}, {:agent_memory_configure, _, _}),
    do: "Project memory disabled. Saved records remain available to the local operator."

  defp render_action(%{"key" => key, "alias" => nil}, {:agent_memory_alias, _, _, _, _}),
    do: "Removed search alias for " <> Sanitize.visible(key)

  defp render_action(%{"key" => key}, {:agent_memory_alias, _, _, _, _}),
    do: "Saved search alias for " <> Sanitize.visible(key)

  defp render_action([], action) when elem(action, 0) == :agent_memory_search,
    do: "No matching memories."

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

  defp render(%{"memory_search" => search} = counts, scope) do
    render(Map.delete(counts, "memory_search"), scope) <> "\n" <> Status.render(search)
  end

  defp render(%{"reindexed" => count}, _), do: "Rebuilt the local index for #{count} decisions."

  defp render(%{"history" => history} = counts, _) do
    "Project #{String.slice(counts["scope"], 0, 12)} · enabled #{counts["enabled"]}\n" <>
      "History · #{history} active · #{counts["history_used"]} stored · #{counts["history_remaining"]} available\n" <>
      "Keys · " <>
      render(
        Map.take(counts, ~w(active available capacity withdrawn expired retired_revisions)),
        "project"
      )
  end

  defp render(%{"active" => _} = counts, _),
    do: counts |> Enum.sort() |> Enum.map_join(" · ", fn {name, n} -> "#{name} #{n}" end)

  defp render(%{"alias" => name} = row, scope),
    do: render(Map.delete(row, "alias"), scope) <> "\nSearch alias · " <> Sanitize.visible(name)

  defp render(%{"excerpt" => text} = row, _), do: reference(row) <> "\n" <> Sanitize.visible(text)
  defp render(row, _), do: "Saved " <> reference(row)

  defp reference(row) do
    source =
      case row do
        %{"origin" => "operator"} -> "operator"
        %{"session_id" => "operator"} -> "operator"
        %{"session_id" => "operator:" <> _} -> "operator"
        _ -> "session #{row["session_id"]}"
      end

    [
      row["key"],
      source,
      "entry #{row["entry_id"]}",
      row["path"],
      row["locator"],
      row["source_workspace"] && "base #{row["source_workspace"]}",
      row["occurred_at"],
      row["expires_at"] && "expires #{row["expires_at"]}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
    |> Sanitize.visible()
  end
end
