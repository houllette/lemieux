defmodule Lemieux.CLI.ProjectMemory.Capture do
  @moduledoc false
  @behaviour Lemieux.Extension

  alias Lemieux.Checkpoint.Git
  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.Indexer
  alias Lemieux.Extensions.AgentMemory.Tool
  alias Lemieux.Extensions.Continuity.EpisodeTool
  alias Lemieux.Extensions.{Retrieval, Workflow}
  alias Lemieux.{Harness, Session}
  alias Lemieux.Memory.Episodes

  @directive ~r/\A(?:project (?:decision|constraint)|remember (?:this )?for (?:this|the) project)\s*:\s*([^\r\n]+)\z/iu
  @sensitive ~r/(?:credential|password|secret|api[ _-]?key|passphrase|private key|bearer\s|token\b|(?:sk|ghp|gho|xoxb)[_-][a-z0-9_-]{8}|:\/\/[^\/\s]*@)/iu
  @test_command ~r/\A(mix test|cargo test|(?:python3? -m )?pytest)(?: [a-zA-Z0-9_\.\/:-]+)*\z/
  # Retain the matching aggregate only. In particular a path argument,
  # arbitrary log suffix, or the output from a different runner cannot
  # become part of a durable source or its search label.
  @mix_result ~r/^([1-9]\d* tests?, 0 failures?|Result: [1-9]\d* passed)(?: \(\d+ (?:doctests?|tests?)(?:, \d+ tests?)?\))?(?:, \d+ (?:skipped|excluded))*\r?$/m
  @pytest_result ~r/^(?:=+ )?([1-9]\d* passed in \d+(?:\.\d+)?s)(?: =+)?\r?$/m
  @cargo_result ~r/^(test result: ok\. [1-9]\d* passed; 0 failed)(?:; \d+ (?:ignored|measured|filtered out))*(?:; finished in \d+(?:\.\d+)?s)?\r?$/m
  @namespace "continuity.sources"
  @required_tools ~w(agent_memory episode_search episode_fetch)

  @impl true
  def init(opts), do: {:ok, Map.new(opts)}

  @impl true
  def describe(config),
    do: %{"capture" => config.access == :read_write, "scope" => config.policy.scope}

  @impl true
  def apply(harness, %{access: :read_only}), do: harness

  def apply(harness, config) do
    if equipped?(harness.tools || []) do
      Harness.append_hooks(harness,
        prepare_next_turn: &audit/2,
        before_tool_call: &guard_record/2,
        stop: fn reason, ctx -> capture(reason, ctx, config.policy) end
      )
    else
      harness
    end
  end

  defp equipped?(tools) do
    Enum.any?(tools, &is_struct(&1, Tool)) and
      Enum.count(tools, &is_struct(&1, EpisodeTool)) == 2
  end

  # Audit only the current turn. A tool result becomes eligible only after
  # an unmodified dispatch, under the same restrictions as the user input.
  # A team inbox appended to the request cannot hide a preceding check.
  defp audit(request, ctx) do
    with true <- equipped?(request.tools) and Retrieval.ordinary_turn?(ctx),
         %{id: prompt_id} <- ctx[:prompt_entry],
         [prompt | latest] <- Enum.drop_while(request.entries, &(&1.id != prompt_id)),
         true <- ctx.original_entry?.(prompt) do
      ids =
        for %{type: :tool_result, payload: %{"name" => "bash"}, id: id} <- Enum.reverse(latest),
            do: id

      ids = Enum.take(ids, 8)
      context = Map.update(request.context, :audit_entry_ids, ids, &Enum.uniq(ids ++ &1))
      {:ok, %{request | context: context}}
    else
      _ -> {:ok, request}
    end
  end

  # Never duplicate a project source in the independent session key store.
  # A correction must retire the only copy that can supply a quotation.
  defp guard_record(%{name: "agent_memory", arguments: %{"action" => "record"}}, ctx) do
    if Enum.any?(Session.audited_input_entries(ctx.session), &directive?/1),
      do: {:deny, "The host handles this project memory. Do not save a duplicate."},
      else: :allow
  end

  defp guard_record(_, _), do: :allow

  defp directive?(%{type: :user, payload: %{"text" => text}}), do: instruction?(text)
  defp directive?(_), do: false

  defp capture(:stop, ctx, policy) do
    with true <- Retrieval.ordinary_turn?(ctx) and not ctx.stop_hook_active,
         true <- ctx.current_input.source in [:unknown, :direct_interactive],
         {:ok, %{value: %{"phase" => phase}}} when phase not in ["planning", "review"] <-
           Workflow.read(ctx.session),
         [%{type: :user} = user | tools] <-
           Session.audited_input_entries(ctx.session, @required_tools),
         [_ | _] = approved <- Enum.reject([decision(user), outcome(tools, ctx.cwd)], &is_nil/1) do
      save(approved, ctx, policy)
    end

    :allow
  end

  defp capture(_, _, _), do: :allow

  @doc "Detects text that reads as an instruction for future turns."
  @spec instruction?(text :: String.t()) :: boolean()
  def instruction?(text), do: Regex.match?(@directive, String.trim(text))

  @doc "Checks text for content that should be withheld from memory processing."
  @spec sensitive?(text :: String.t()) :: boolean()
  def sensitive?(text), do: Regex.match?(@sensitive, text)

  defp decision(%{type: :user, payload: %{"text" => text}, meta: meta} = entry)
       when byte_size(text) <= 640 do
    with true <- meta["authored_ranges"] in [nil, [[0, byte_size(text)]]],
         [_, quote] <- Regex.run(@directive, String.trim(text)),
         true <- byte_size(quote) <= 512 and not sensitive?(text) do
      {entry, %{kind: :decision, excerpt: quote}}
    else
      _ -> nil
    end
  end

  defp decision(_), do: nil

  # The command's typed exit status and a narrow aggregate are both
  # required. Keep no arbitrary log lines. HEAD identifies the base of the
  # working tree at completion, never a claim that a clean commit passed.
  defp outcome(tools, cwd) do
    with {entry, runner, summary} <- Enum.find_value(Enum.reverse(tools), &success/1),
         {:ok, revision} <- Git.revision(cwd) do
      {entry, %{kind: :outcome, excerpt: summary, locator: runner, workspace_revision: revision}}
    else
      _ -> nil
    end
  end

  defp success(
         %{
           payload:
             %{
               "name" => "bash",
               "arguments" => %{"command" => cmd},
               "error" => false,
               "output" => output,
               "structured_content" => %{"status" => "exited", "exit_status" => 0}
             } = payload
         } = entry
       ) do
    with true <- payload["hook_rewritten"] in [nil, false],
         [_, command] <- Regex.run(@test_command, cmd),
         {runner, pattern} = check(command),
         [_, summary] <- Regex.run(pattern, output) do
      {entry, runner, summary}
    else
      _ -> nil
    end
  end

  defp success(_), do: nil

  defp check("mix test"), do: {"mix test", @mix_result}
  defp check("cargo test"), do: {"cargo test", @cargo_result}
  defp check(_), do: {"pytest", @pytest_result}

  defp save(approved, ctx, policy) do
    with {:ok, grant} <- ProjectMemory.grant(policy, :capture),
         {:ok, doc} <- Session.document(ctx.session, @namespace),
         ids = Enum.map(approved, fn {e, _} -> e.id end),
         {:ok, _} <- Session.put_document(ctx.session, @namespace, doc.revision, %{"ids" => ids}) do
      for {entry, attrs} <- approved do
        id = entry.id
        result = Episodes.put(grant, %{id: id}, [{ctx.session_id, entry, attrs}])
        notify(ctx, id, result)
      end
    end
  end

  defp notify(%{session: session} = ctx, id, result) do
    saved = match?({:ok, _}, result)
    if saved, do: Indexer.changed(ctx.supervisor, session)
    status = if saved, do: "saved", else: "unavailable"

    with {:ok, doc} <- Session.document(session, "continuity.capture") do
      Session.put_document(session, "continuity.capture", doc.revision, %{
        "id" => id,
        "status" => status
      })
    end
  end
end
