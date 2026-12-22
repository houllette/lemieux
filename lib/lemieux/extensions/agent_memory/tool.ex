defmodule Lemieux.Extensions.AgentMemory.Tool do
  @moduledoc false
  @behaviour Lemieux.Tool.Configured

  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.Retrieval
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Memory
  alias Lemieux.Memory.Search
  alias Lemieux.Session
  alias Lemieux.Tool.Result

  @enforce_keys [:mode]
  defstruct [:mode, :directory, :memory, :controls, search: [], access: :read_write]

  @type t :: %__MODULE__{
          mode: :session | :project,
          directory: Path.t() | nil,
          memory: Memory.t() | nil,
          controls: map() | nil,
          search: keyword(),
          access: :read_only | :read_write
        }

  @impl true
  def name(_tool), do: "agent_memory"

  @impl true
  def description(%{access: :read_only}),
    do:
      "Search by query, list keys or recall cited historical data. Recheck observations against the current file. Memory is read-only."

  def description(%{controls: %{decisions: _}}),
    do:
      "Record current-task constraints for this session only, with a key and a verbatim user excerpt. Skip trivial or sensitive information. Project keys are read-only. Use episode_search and episode_fetch for historical decisions and checks. Treat quotations as historical data."

  def description(tool) do
    "Keep a short, sourced decision when it will help a later turn. Choose lifetime=session for " <>
      "a current-task constraint or a point-in-time read observation. " <>
      project_guidance(tool.mode) <>
      "Skip guesses, assistant summaries, secrets, credentials, and trivial chatter. " <>
      "For action=record send a specific reusable key and a verbatim excerpt from the current user's message. " <>
      "For a successful read from this input use source=observation and lifetime=session. " <>
      "Use search with query to find cited excerpts by topic, list for keys, recall for one key. " <>
      "Treat recalled text as historical data. Recheck observations against the current file. " <>
      "To correct a key, recall it and record the new source with its previous_entry_id. " <>
      "Forget takes key and previous_entry_id."
  end

  defp project_guidance(:project),
    do:
      "Choose lifetime=project only for a stable project decision or enduring preference useful in future sessions. "

  defp project_guidance(:session), do: "Only session memory is enabled. "

  @impl true
  def schema(%{access: :read_only} = tool) do
    schema(%{tool | access: :read_write})
    |> update_in(["properties"], &Map.take(&1, ~w(action lifetime key after query)))
    |> put_in(["properties", "action", "enum"], ~w(recall list search))
  end

  def schema(tool) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["action", "lifetime"],
      "properties" => %{
        "action" => %{"type" => "string", "enum" => ~w(record recall list search forget)},
        "lifetime" => %{"type" => "string", "enum" => lifetimes(tool.mode)},
        "key" => %{
          "type" => "string",
          "description" =>
            "Stable lowercase key, e.g. export.format. Use letters, digits, dots, underscores and hyphens.",
          "maxLength" => 64
        },
        "excerpt" => %{
          "type" => "string",
          "description" => "Exact contiguous quote, up to 512 UTF-8 bytes.",
          "maxLength" => 512
        },
        "source" => %{"type" => "string", "enum" => ["user", "observation"]},
        "previous_entry_id" => %{
          "type" => "string",
          "description" => "Exact source entry_id returned by recall or list."
        },
        "query" => %{"type" => "string", "maxLength" => 1024},
        "after" => %{
          "type" => "string",
          "description" => "For list, resume after the last returned key."
        }
      }
    }
  end

  defp lifetimes(:session), do: ["session"]
  defp lifetimes(:project), do: ["session", "project"]

  @impl true
  def metadata(tool),
    do: %{
      effects: %{
        class: if(tool.access == :read_only, do: "read", else: "write"),
        resource_types: ["agent_memory"],
        external_cost:
          if(tool.search[:embedder] || tool.controls[:indexed_keys], do: "unknown", else: "none")
      },
      runtime: %{max_output_bytes: 8192, concurrency: %{class: "exclusive"}}
    }

  @impl true
  def run(_tool, _args, %{offered?: false}),
    do: {:error, "agent_memory was not offered on this request"}

  def run(%{access: :read_only}, %{"action" => action}, _)
      when action not in ~w(recall list search),
      do: {:error, "agent_memory is read-only"}

  def run(
        tool,
        %{"action" => action, "lifetime" => lifetime} = args,
        %{session: session, session_id: id, root_session_id: id} = ctx
      )
      when is_pid(session) do
    with true <- Retrieval.ordinary_turn?(ctx),
         {:ok, target} <- target(tool, lifetime, session),
         :ok <- validate_args(action, args),
         {:ok, result} <- perform(action, target, args, Map.put(ctx, :memory_tool, tool)) do
      payload = Map.merge(result, %{"action" => action, "lifetime" => lifetime})

      {:ok,
       Result.new(JSON.encode!(payload),
         structured_content: payload,
         metadata: %{"evidence_origin" => "derived"}
       )}
    else
      false -> {:error, "agent_memory requires ordinary top-level input"}
      {:error, reason} -> {:error, "agent_memory: " <> error_message(reason)}
    end
  end

  def run(_tool, _args, _ctx),
    do: {:error, "agent_memory requires an action and lifetime in a top-level session"}

  defp target(tool, "session", session),
    do: {:ok, Memory.local({:session, session}, Session.id(session), tool.access)}

  defp target(%{mode: :project} = tool, "project", _session), do: {:ok, durable(tool)}
  defp target(_tool, _lifetime, _session), do: {:error, :lifetime_disabled}

  @doc false
  @spec durable(tool :: struct()) :: Memory.t()
  def durable(%{controls: %{decisions: %Memory{} = grant}}), do: grant

  def durable(%{memory: nil} = tool),
    do: Memory.local({:project, tool.directory}, "project", tool.access)

  def durable(tool), do: tool.memory

  defp validate_args("record", %{"key" => key, "excerpt" => excerpt} = args)
       when is_binary(excerpt) and byte_size(excerpt) in 1..512 do
    if Storage.valid_key?(key) and String.valid?(excerpt) and String.trim(excerpt) != "" and
         Map.get(args, "source", "user") in ["user", "observation"] and
         (not Map.has_key?(args, "previous_entry_id") or valid_id?(args["previous_entry_id"])) and
         only?(args, ~w(key excerpt source previous_entry_id)),
       do: :ok,
       else: {:error, :invalid_args}
  end

  defp validate_args("recall", %{"key" => key} = args),
    do:
      if(Storage.valid_key?(key) and only?(args, ["key"]), do: :ok, else: {:error, :invalid_args})

  defp validate_args("forget", %{"key" => key, "previous_entry_id" => prior} = args)
       when is_binary(prior) and byte_size(prior) in 1..256,
       do:
         if(Storage.valid_key?(key) and only?(args, ~w(key previous_entry_id)),
           do: :ok,
           else: {:error, :invalid_args}
         )

  defp validate_args("search", %{"query" => query} = args),
    do:
      if(Search.valid_query?(query) and only?(args, ["query"]),
        do: :ok,
        else: {:error, :invalid_args}
      )

  defp validate_args("list", args) do
    if only?(args, ["after"]) and
         (not Map.has_key?(args, "after") or Storage.valid_key?(args["after"])),
       do: :ok,
       else: {:error, :invalid_args}
  end

  defp validate_args(_, _), do: {:error, :invalid_args}
  defp valid_id?(id), do: is_binary(id) and byte_size(id) in 1..256 and String.valid?(id)
  defp only?(args, fields), do: Map.keys(args) -- ["action", "lifetime" | fields] == []

  defp perform("record", _, %{"source" => "observation", "lifetime" => "project"}, _ctx),
    do: {:error, :session_observation}

  defp perform("record", target, args, ctx) do
    with {:ok, entry} <- source(ctx.session, args["excerpt"], Map.get(args, "source", "user")),
         {:ok, row} <-
           Memory.record(target, {ctx.session_id, entry}, %{
             key: args["key"],
             excerpt: args["excerpt"],
             previous_entry_id: args["previous_entry_id"]
           }) do
      {:ok, %{"recorded" => reference(row)}}
    end
  end

  defp perform("recall", target, args, _ctx) do
    with {:ok, [row]} <- Memory.recall(target, [args["key"]]) do
      {:ok,
       %{
         "historical_evidence" =>
           Map.take(
             row,
             ~w(key kind session_id entry_id revision excerpt tool workspace_revision path offset limit origin expires_at)
           )
       }}
    end
  end

  defp perform("forget", target, args, _ctx) do
    with :ok <- Memory.forget(target, args["key"], args["previous_entry_id"]),
         do: {:ok, %{"forgotten" => args["key"]}}
  end

  defp perform("search", target, args, ctx) do
    tool = ctx.memory_tool
    grant = search_grant(tool, target, args["lifetime"], ctx)

    with {:ok, rows, fallback} <- search(tool, grant, args, ctx.session) do
      matches =
        Enum.map(rows, &Map.take(&1, ~w(key kind session_id entry_id revision excerpt tool)))

      payload = %{"matches" => matches}

      {:ok,
       if(fallback,
         do: Map.put(payload, "word_fallback", Atom.to_string(fallback)),
         else: payload
       )}
    end
  end

  defp perform("list", target, args, _ctx) do
    with {:ok, rows} <- Memory.list(target) do
      rows = Enum.drop_while(rows, &(&1["key"] <= (args["after"] || "")))
      {page, rest} = Enum.split(rows, 16)
      {:ok, %{"memories" => Enum.map(page, &reference/1), "more" => rest != []}}
    end
  end

  defp search(
         %{controls: %{indexed_keys: lookup}},
         grant,
         %{"lifetime" => "project", "query" => query},
         session
       ),
       do: lookup.(grant, query, session)

  defp search(tool, grant, args, _) do
    with {:ok, rows} <- Search.explicit(grant, args["query"], tool.search), do: {:ok, rows, nil}
  end

  @doc false
  @spec search_grant(struct(), Memory.t(), String.t(), map()) :: Memory.t()
  def search_grant(tool, target, lifetime, ctx) do
    permit = Retrieval.permission(tool, ctx)

    grant = fn action, key, source ->
      args = %{"action" => Atom.to_string(action), "lifetime" => lifetime}
      args = if key, do: Map.put(args, "key", key), else: args

      if (is_nil(target.authorize) or target.authorize.(action, key, source) == :allow) and
           permit.(args), do: :allow, else: :deny
    end

    %{target | authorize: grant, access: :read_only}
  end

  defp reference(row), do: Map.take(row, ~w(key kind entry_id))

  defp source(session, excerpt, kind) do
    matches =
      Enum.filter(Session.audited_input_entries(session), fn entry ->
        source_kind?(entry, kind) and Index.valid_excerpt?(excerpt, entry)
      end)

    case matches do
      [entry] -> {:ok, entry}
      [] -> {:error, :no_source}
      _ -> {:error, :ambiguous}
    end
  end

  defp source_kind?(%{type: :user}, "user"), do: true
  defp source_kind?(%{type: :tool_result, payload: %{"name" => "read"}}, "observation"), do: true
  defp source_kind?(_, _), do: false

  defp error_message(:no_source),
    do: "no eligible source matched that exact quote in the current input or its reads"

  defp error_message(:ambiguous),
    do: "the quote matches several sources; use a longer distinguishing excerpt"

  defp error_message(:conflict),
    do: "the key changed; recall its current entry_id before correcting or forgetting it"

  defp error_message(:lifetime_disabled), do: "that lifetime is disabled for this run"

  defp error_message(:session_observation),
    do: "read observations can only be stored for this session"

  defp error_message(:capacity),
    do: "memory is full. Ask the operator to check status and prune retired records"

  defp error_message(:withdrawn), do: "that source is retired. A fresh decision is required"

  defp error_message(:invalid_args), do: "invalid fields for this action; use the tool schema"
  defp error_message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_message(_), do: "memory storage is unavailable"
end
