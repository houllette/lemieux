defmodule Lemieux.Extensions.Team.Tool do
  @moduledoc false
  @behaviour Lemieux.Tool.Configured

  alias Lemieux.Agent.Team
  alias Lemieux.Agent.Team.{Board, Policy}
  alias Lemieux.Checkpoint
  alias Lemieux.Extensions.Team.Status
  alias Lemieux.Tool.Result

  @enforce_keys [:role]
  @derive {Inspect, only: [:role]}
  defstruct [:role, :policy, :server, :checkpoints]
  @type t :: %__MODULE__{}

  @doc "Constructs a capability bound to the live coordinator. The session supplies its identity."
  @spec peer(server :: pid(), independent? :: boolean()) :: t()
  def peer(server, independent?),
    do: %__MODULE__{role: if(independent?, do: :independent, else: :peer), server: server}

  @impl true
  def name(%{role: :writer}), do: "team_write"
  def name(_tool), do: "team"

  @impl true
  def metadata(tool) do
    effects =
      if tool.role == :writer,
        do: %{class: "write", resource_types: ["file"]},
        else: %{class: "delegated_read", resource_types: ["agent_tree"]}

    %{effects: effects, runtime: %{timeout_ms: 120_000, concurrency: %{class: "exclusive"}}}
  end

  @impl true
  def description(%{role: :writer, policy: policy}) do
    """
    Only spawn and integrate writers here. Spawn with task, optional name and profile
    (#{profiles(policy, true)}) and disjoint relative paths. End a directory with /.
    The user's model choice overrides profile defaults. Check the returned model.
    Writers have isolated Git snapshots and no shell. Leave their paths untouched here.
    Call the separate team tool to wait and review each page. Then use team_write
    with action integrate and digests (accepted name/digest pairs) together.
    Built-in checks are structural. Verify behavior in the lead after integration.
    """
  end

  def description(%{role: :lead, policy: policy}) do
    """
    Manage retained sessions for broad work. Spawn a reader with task, optional name and profile
    (#{profiles(policy, false)}). The user's model choice overrides profile defaults.
    Check the returned model. Assign follow-up work by name. After a restart use reopen with
    name and a fresh task for a previously settled reader. Optional task_id and dependencies.
    In swarm mode offer tasks for peers to claim. Send text with to for a direct message
    or topic for a post. Subscribe to topics, check status (optional name or task_id)
    and wait until idle or change without polling.
    Use this tool to review a writer by name. Follow offset=next_offset until you get a digest.
    Messages arrive automatically.
    Cancel by name or stop the team. Up to #{policy.settings["max_members"]} members,
    #{policy.settings["max_active"]} active.
    """
  end

  def description(%{role: :independent}),
    do:
      "Communicate directly with lead. New messages arrive automatically. Read inbox or outbox for history."

  def description(_peer),
    do: """
    Check status for teammates and assignments. In swarm mode claim an open task by task_id.
    Message a peer or lead using to, or publish on a topic. Subscribe to relevant topics.
    Messages arrive automatically. A direct question or handoff may wake an idle member.
    Use inbox, outbox and board to read earlier posts.
    """

  defp profiles(policy, writer?) do
    policy
    |> Policy.profiles(writer?)
    |> Enum.sort()
    |> Enum.map_join(", ", fn name ->
      spec = policy.profiles[name]

      details =
        [spec["model"], spec["reasoning_effort"], if(spec["independent"], do: "independent")]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(", ")

      if details == "", do: JSON.encode!(name), else: ~s|"#{name}" (#{details})|
    end)
  end

  defp actions(:writer), do: ~w(spawn integrate)
  defp actions(:independent), do: ~w(status message inbox outbox)
  defp actions(:peer), do: ~w(status claim) ++ Board.actions()

  defp actions(:lead),
    do: ~w(spawn assign reopen offer mode status wait review cancel stop) ++ Board.actions()

  @impl true
  def schema(%{role: role} = tool) do
    fields = role |> properties() |> profile_names(tool)

    %{
      "type" => "object",
      "required" => ["action"],
      "additionalProperties" => false,
      "properties" => Map.put(fields, "action", %{"type" => "string", "enum" => actions(role)})
    }
  end

  # Some models copied the entire name and model label into the profile
  # argument. Advertise exactly the identifiers this tool can launch.
  defp profile_names(fields, %{policy: policy, role: role})
       when is_map(policy) and role in [:lead, :writer] do
    names = policy |> Policy.profiles(role == :writer) |> Enum.sort()
    if names == [], do: fields, else: put_in(fields, ["profile", "enum"], names)
  end

  defp profile_names(fields, _tool), do: fields

  @string %{"type" => "string"}
  @positive %{"type" => "integer", "minimum" => 0}
  @assignment %{
    "name" =>
      Map.put(
        @string,
        "description",
        "Set name on spawn if peers will address this member by name. Omit for an automatic name. Use the returned member on later actions."
      ),
    "profile" => @string,
    "reasoning_effort" =>
      Map.put(
        @string,
        "description",
        "Omit on spawn when the user or profile chose an effort. Otherwise use a level supported by the model."
      ),
    "task_id" =>
      Map.put(
        @string,
        "description",
        "Omit for automatic assignment on new tasks, including follow-ups. Use an existing id for status or messages."
      ),
    "task" =>
      Map.put(@string, "description", "Scope, evidence or deliverable, interfaces and checks."),
    "dependencies" => %{"type" => "array", "items" => @string, "maxItems" => 6}
  }
  defp properties(:writer) do
    pair = %{
      "type" => "object",
      "required" => ["name", "digest"],
      "properties" => %{"name" => @string, "digest" => @string},
      "additionalProperties" => false
    }

    Map.merge(@assignment, %{
      "paths" => %{"type" => "array", "items" => @string, "maxItems" => 16},
      "digests" => %{"type" => "array", "items" => pair, "maxItems" => 8}
    })
  end

  defp properties(:lead) do
    Board.properties()
    |> Map.merge(@assignment)
    |> Map.merge(%{
      "mode" => %{"type" => "string", "enum" => ~w(orchestrated swarm)},
      "until" => %{"type" => "string", "enum" => ~w(idle change)},
      "timeout_ms" => Map.put(@positive, "maximum", Team.Wait.max_timeout()),
      "offset" => @positive
    })
  end

  defp properties(:independent), do: Map.drop(Board.properties(), ["topic"])
  defp properties(:peer), do: Board.properties()

  @impl true
  def run(_tool, _attrs, %{offered?: false}),
    do: {:error, "Team tool was not offered for this request."}

  # Guessing which destination to keep could publish a private message.
  def run(%{role: role}, %{"action" => "message", "to" => to, "topic" => topic}, _context)
      when role in [:lead, :peer] and not is_nil(to) and not is_nil(topic) do
    {:error,
     "invalid_message. Both to and topic were supplied. For a direct message remove topic. For a public post remove to. Put the entire message in text."}
  end

  def run(tool, attrs, context) when is_map(attrs) do
    with true <- attrs["action"] in actions(tool.role),
         true <- Map.keys(attrs) -- Map.keys(schema(tool)["properties"]) == [],
         limit = output_limit(context),
         {:ok, result} <- execute(tool, bound(attrs, limit), context) do
      result = Status.project(result, attrs, limit, tool.role)
      respond(attrs["action"], result, limit)
    else
      false -> {:error, "Invalid team action or unknown arguments. " <> hint(tool.role, attrs)}
      {:error, reason} -> {:error, "Team: " <> failure(reason, tool.role)}
    end
  end

  def run(_tool, _attrs, _context), do: {:error, "Team arguments must be an object."}

  defp output_limit(context) do
    declared = get_in(context, [:tool_descriptor, "runtime", "max_output_bytes"]) || 30_000
    min(context[:tool_output_bytes] || 30_000, declared)
  end

  # The coordinator must know the actual output budget before acknowledging
  # a review page or changing the checkout. The model cannot set these fields.
  defp bound(%{"action" => "review"} = attrs, limit), do: Map.put(attrs, :max_bytes, limit)

  defp bound(%{"action" => "integrate"} = attrs, limit) do
    empty = Result.new("", metadata: changes([]))
    envelope = byte_size(JSON.encode!(Result.to_map(empty))) - byte_size(JSON.encode!([]))
    Map.put(attrs, :path_bytes, limit - envelope)
  end

  defp bound(attrs, _limit), do: attrs

  defp changes(paths), do: %{"workspace_changes" => paths}

  # A successful integration needs to trigger verification even when the
  # host turned off Git checkpoints. Reserve audit space for the exact
  # changed paths before deciding whether to include the detailed receipt.
  defp respond("integrate", %{"paths" => paths} = result, limit) do
    metadata = changes(paths)
    receipt = Result.new(JSON.encode!(result), structured_content: result, metadata: metadata)

    if fits?(receipt, limit), do: {:ok, receipt}, else: compact(limit, metadata)
  end

  defp respond(action, result, limit) do
    text = JSON.encode!(result)

    cond do
      byte_size(text) <= limit ->
        # Dropping a duplicate audit copy is preferable to adding a
        # truncation marker that cuts a valid JSON review page in half.
        metadata = progress(action, result)
        receipt = Result.new(text, structured_content: result, metadata: metadata)

        if fits?(receipt, limit),
          do: {:ok, receipt},
          else: {:ok, %{receipt | structured_content: nil}}

      action in ~w(status wait inbox outbox board review) ->
        {:error, "Team response exceeds the host output limit. Narrow the request."}

      true ->
        compact(limit, %{})
    end
  end

  # A large roster can leave room for the model text alone. Keep the
  # progress signal even when there is no structured status for the guard.
  defp progress(action, result) when action in ~w(status wait),
    do: if(Status.in_progress?(result), do: %{"in_progress" => true}, else: %{})

  defp progress(_action, _result), do: %{}

  # A completed mutation must not be retried because its receipt was bulky.
  defp compact(limit, metadata) do
    receipt = %{"recorded" => true}
    text = Lemieux.Tool.truncate(JSON.encode!(receipt), limit)
    result = Result.new(text, structured_content: receipt, metadata: metadata)

    if metadata == %{} or fits?(result, limit),
      do: {:ok, result},
      else: {:ok, %{result | structured_content: nil}}
  end

  defp fits?(result, limit), do: byte_size(JSON.encode!(Result.to_map(result))) <= limit

  defp execute(%{server: pid}, attrs, context) when is_pid(pid),
    do: Team.member(pid, context.session, attrs)

  # The lead can check the launch choices before spending a request on
  # a worker. A cold resume may already have a roster. Prefer that durable
  # view and never start a coordinator just to answer a status question.
  defp execute(%{role: :lead, policy: policy}, %{"action" => "status"} = attrs, context) do
    case Team.lead(context.session, attrs, policy, false) do
      {:error, :no_team} -> {:ok, Status.initial(policy.settings, context.session)}
      result -> result
    end
  end

  defp execute(
         %{role: :writer, checkpoints: dir} = tool,
         %{"action" => "integrate"} = attrs,
         context
       )
       when is_binary(dir) do
    Checkpoint.around(
      dir,
      context,
      fn -> Team.lead(context.session, attrs, tool.policy, true) end,
      subject: "team writer integration"
    )
  end

  defp execute(tool, attrs, context),
    do: Team.lead(context.session, attrs, tool.policy, tool.role == :writer)

  defp failure(:invalid_message, :independent),
    do:
      ~s(invalid_message. Include text and send directly to lead. Try {"action":"message","to":"lead","text":"Which cases need review?"})

  defp failure(:invalid_message, role) do
    target = if role == :lead, do: ~s("topic":"team"), else: ~s("to":"lead")

    ~s(invalid_message. Include text and exactly one of to or topic. Try {"action":"message",#{target},"text":"Which tests cover this?"})
  end

  defp failure(:unknown_member, :independent),
    do: "unknown_member. Send direct messages only to lead."

  defp failure(:unknown_member, _role),
    do:
      "unknown_member. Call team with action status. Check the assigned member name and profile before retrying. Never guess a recipient."

  defp failure(:invalid_task_id, _role),
    do: "invalid_task_id. Omit task_id for a new task or use a fresh identifier."

  defp failure(:not_recoverable, _role),
    do:
      "not_recoverable. Only reopen settled readers after a restart. Use assign for an available member. Report failed work if it cannot be recovered."

  defp failure(:invalid_name, _role),
    do:
      "invalid_name. Use 1–48 letters (A-Z, a-z), digits, underscores or hyphens. The name lead is reserved."

  defp failure(:invalid_wait, _role),
    do:
      "invalid_wait. Use until idle or change. Omit timeout_ms or choose 0 to #{Team.Wait.max_timeout()}."

  defp failure(:unknown_profile, _role),
    do: "unknown_profile. Pass the profile name alone or omit profile to use the default."

  defp failure(:path_receipt_too_large, _role),
    do: "Changed paths exceed the output limit. Integrate fewer writers at once."

  defp failure(reason, role) when reason in [:no_team, :action_not_allowed],
    do: Atom.to_string(reason) <> ". " <> hint(role)

  defp failure({:integration_unresolved, id, _, _}, role),
    do: failure({:unresolved_integration, id}, role)

  defp failure({:unresolved_integration, id}, _role) do
    if Team.Integration.transaction_id?(id),
      do:
        "Rollback unresolved for #{id}. Preserve current edits. Report the transaction id to the operator for inspection and guarded recovery before retrying.",
      else: "Rollback unresolved. Preserve current edits and request operator review."
  end

  defp failure({:integration_interrupted, id, _}, _role) do
    if Team.Integration.transaction_id?(id),
      do:
        "Integration #{id} was interrupted. Check the working tree and report the transaction id.",
      else: "Integration was interrupted. Check the working tree."
  end

  defp failure(reason, _role) when is_atom(reason), do: Atom.to_string(reason)
  defp failure({reason, _detail}, role) when is_atom(reason), do: failure(reason, role)
  defp failure(_reason, _role), do: "operation failed"

  defp hint(:writer, %{"action" => action}) do
    if action in actions(:lead) and action not in actions(:writer),
      do: "Call the separate team tool with action #{action}. Keep the existing member.",
      else: hint(:writer)
  end

  defp hint(:lead, %{"action" => "wait"}), do: failure(:invalid_wait, :lead)

  defp hint(:lead, %{"action" => "integrate"}),
    do: "Use team_write when available, with action integrate and digests (name/digest pairs)."

  defp hint(:lead, %{"action" => "spawn", "paths" => _}),
    do: "Use team_write when available to spawn a writer. Omit paths for a reader."

  defp hint(role, %{"action" => "message"}),
    do: failure(:invalid_message, role)

  defp hint(role, _attrs), do: hint(role)

  defp hint(:lead), do: "Start with action spawn and a concrete task."
  defp hint(:writer), do: "Use spawn with task and paths, or integrate with reviewed digests."
  defp hint(role), do: "Use an available action such as " <> Enum.join(actions(role), ", ") <> "."
end
