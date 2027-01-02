defmodule Lemieux.CLI.TeamPlan do
  @moduledoc false

  alias Lemieux.CLI.Teams
  alias Lemieux.Extensions.Planning
  alias Lemieux.Extensions.Planning.Brief
  alias Lemieux.Extensions.Workflow
  alias Lemieux.Session

  @fields ~w(mode lead member goal success constraints)a
  @optional ~w(steps lead_effort member_effort)a
  @limits %{
    lead: 256,
    member: 256,
    lead_effort: 32,
    member_effort: 32,
    steps: 24_576,
    feedback: 4096
  }

  @doc "The wizard and the durable brief use the same UTF-8 byte limits."
  @spec limit(field :: atom()) :: pos_integer()
  def limit(field) when field in [:goal, :success, :constraints], do: Brief.limit(field)
  def limit(field), do: Map.fetch!(@limits, field)

  @doc false
  @spec effort?(level :: term()) :: boolean()
  def effort?(level) do
    is_binary(level) and byte_size(level) <= limit(:lead_effort) and String.valid?(level) and
      level != "default" and Regex.match?(~r/\A[a-z0-9_-]+\z/, level)
  end

  @doc "Enters the read-only workflow before the host can submit the first prompt."
  @spec begin(session :: Session.session(), spec :: map()) :: {:ok, String.t()} | {:error, term()}
  def begin(session, spec) do
    with :ok <- validate(spec),
         :ok <- ready(session),
         {:ok, workflow} <- Workflow.read(session),
         false <- Map.has_key?(workflow.value, "required_plan"),
         brief = Map.new(fields(spec), &{Atom.to_string(&1), spec[&1]}),
         intent = %{"kind" => "team", "brief" => brief},
         {:ok, _} <- Workflow.enter(session, "planning", %{"required_plan" => intent}) do
      {:ok, draft(spec)}
    else
      true -> {:error, :team_plan_already_started}
      error -> error
    end
  end

  @doc "Plan projection, catalog filtering and call-time enforcement must survive hook overrides."
  @spec workflow_hooks?(hooks :: term()) :: boolean()
  def workflow_hooks?(hooks) do
    is_list(hooks) and {:prepare_next_turn, &Planning.prepare/2} in hooks and
      {:prepare_next_turn, &Workflow.prepare/2} in hooks and
      {:before_tool_call, &Workflow.check/2} in hooks
  end

  @doc "Detects the wizard's mandatory workflow while a cold resume reads its transcript."
  @spec required_entry?(entry :: Lemieux.Entry.t()) :: boolean()
  def required_entry?(%{
        type: :extension_state,
        payload: %{
          "namespace" => "lemieux.workflow",
          "value" => %{"required_plan" => %{"kind" => "team"}}
        }
      }),
      do: true

  def required_entry?(_entry), do: false

  # The planning hook hides team tools from model requests. Inspect the
  # underlying host catalog, which can independently disable either tool.
  defp ready(session) do
    if workflow_hooks?(Session.delegation_context(session).hooks) do
      local =
        for %{name: name, enabled?: true, source: :local} <- Session.tool_status(session),
            do: name

      cond do
        "todo" not in local -> {:error, :planning_not_applied}
        "team" not in local -> {:error, :teams_disabled}
        true -> :ok
      end
    else
      {:error, :workflow_not_applied}
    end
  end

  defp fields(spec), do: @fields ++ Enum.filter(@optional, &Map.has_key?(spec, &1))

  defp validate(%{mode: mode} = spec) when mode in ~w(orchestrated swarm) do
    if Enum.all?(fields(spec) -- [:mode], &valid_text?(&1, spec[&1])),
      do: :ok,
      else: {:error, :invalid_team_brief}
  end

  defp validate(_spec), do: {:error, :invalid_team_brief}

  defp valid_text?(field, text) when field in [:lead_effort, :member_effort], do: effort?(text)

  defp valid_text?(field, text) do
    is_binary(text) and byte_size(text) <= limit(field) and String.valid?(text) and
      (field in [:success, :constraints, :steps] or String.trim(text) != "")
  end

  @doc "Returns the exact proposed obligations, or an empty summary until a fresh draft exists."
  @spec review(session :: Session.session()) ::
          {:ok, %{spec: map(), revision: non_neg_integer(), summary: String.t()}}
          | :none
          | {:error, term()}
  def review(session) do
    with {:ok, %{value: workflow}} <- Workflow.read(session),
         true <- workflow["phase"] == "planning",
         {:ok, spec} <- current_brief(session, workflow),
         {:ok, plan} <- Planning.read(session) do
      summary = if plan.revision > workflow["after_revision"], do: summary(plan.value), else: ""
      {:ok, %{spec: spec, revision: plan.revision, summary: summary}}
    else
      false -> :none
      {:error, :not_team_plan} -> :none
      error -> error
    end
  end

  # The coordinator can call authorize/1 while serving a tool. Only the
  # planner and review screen may query it for the current assignment mode.
  defp current_brief(session, workflow) do
    with {:ok, spec} <- brief(workflow),
         do: {:ok, %{spec | mode: Teams.planning_mode(session, spec.mode)}}
  end

  defp brief(%{"required_plan" => %{"kind" => "team", "brief" => data}}) when is_map(data) do
    keys = @fields ++ Enum.filter(@optional, &Map.has_key?(data, Atom.to_string(&1)))
    spec = Map.new(keys, &{&1, data[Atom.to_string(&1)]})
    with :ok <- validate(spec), do: {:ok, spec}
  end

  defp brief(%{"required_plan" => %{"kind" => "team"}}), do: {:error, :invalid_team_brief}
  defp brief(_workflow), do: {:error, :not_team_plan}

  # The ordinary compact projection omits owners. A human approving
  # assignments needs every active task, including its owner and edges.
  defp summary(plan) do
    by_id = Map.new(plan["tasks"], &{&1["id"], &1})

    Enum.map_join(Planning.tasks(plan), "\n", fn task ->
      id = task["id"]
      original = by_id[id]
      owner = if original["owner"], do: " (owner #{original["owner"]})"
      parent = if task["parent_id"], do: " (under #{task["parent_id"]})"

      dependencies =
        if original["depends_on"] != [],
          do: " (depends on #{Enum.join(original["depends_on"], ", ")})"

      "#{id} [#{task["status"]}]#{owner}#{parent}#{dependencies} #{task["title"]}"
    end)
  end

  @doc "Commits approval of the displayed draft before returning the execution prompt."
  @spec approve(
          session :: Session.session(),
          revision :: non_neg_integer(),
          mode :: String.t() | nil
        ) ::
          {:ok, String.t()} | {:error, term()}
  def approve(session, revision, mode \\ nil) do
    with {:ok, %{revision: ^revision, summary: summary, spec: spec}} <- review(session),
         true <- summary != "",
         :ok <- check_mode(mode, spec.mode),
         :ok <- ready(session),
         {:ok, _} <- Workflow.approve(session, revision) do
      {:ok, execute(spec, revision)}
    else
      {:ok, _other} -> {:error, :stale_plan}
      :none -> {:error, :no_pending_team_plan}
      false -> {:error, :no_plan_to_approve}
      error -> error
    end
  end

  defp check_mode(expected, mode) when expected in [nil, mode], do: :ok
  defp check_mode(_, _), do: {:error, :stale_team_mode}

  @doc "Revokes execution permission before asking the lead for a revised draft."
  @spec revise(session :: Session.session(), feedback :: String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def revise(session, feedback) do
    with {:ok, %{value: workflow}} <- Workflow.read(session),
         {:ok, spec} <- current_brief(session, workflow),
         true <- valid_text?(:feedback, feedback),
         :ok <- ready(session),
         {:ok, _} <- Workflow.enter(session, "planning", %{"topic" => feedback}) do
      {:ok, draft(spec) <> "\nRevise the saved plan using this feedback.\n#{feedback}"}
    else
      false -> {:error, :invalid_plan_feedback}
      error -> error
    end
  end

  @doc "Rechecks durable wizard approval for dispatches outside the lead's normal tool loop."
  @spec authorize(session :: Session.session()) :: :ok | {:error, term()}
  def authorize(session) do
    with {:ok, %{value: workflow}} <- Workflow.read(session),
         {:ok, _} <- brief(workflow),
         true <- workflow["phase"] == "approved",
         true <- workflow_hooks?(Session.delegation_context(session).hooks),
         :allow <- Workflow.check(%{name: "team"}, %{session: session}) do
      :ok
    else
      {:error, :not_team_plan} -> :ok
      _ -> {:error, :team_plan_not_approved}
    end
  end

  defp objective(spec) do
    """
    Requested team mode is #{spec.mode}. The initial choices were #{choice(spec.lead, spec[:lead_effort])} for the lead
    and #{choice(spec.member, spec[:member_effort])} for new members. Current host settings can change after a restart.

    Goal
    #{spec.goal}

    Success criteria
    #{if String.trim(spec.success) == "", do: "Infer concrete verification steps from the goal and present them for review.", else: spec.success}

    Constraints
    #{if String.trim(spec.constraints) == "", do: "Respect the current workspace rules and host permissions.", else: spec.constraints}
    """
  end

  defp choice(model, nil), do: model
  defp choice(model, level), do: "#{model} (#{level} effort)"

  defp proposed_steps(%{steps: steps}) when steps != "" do
    """
    Proposed steps from the planning conversation
    #{steps}

    Adapt these steps into assignments. Keep the agreed outcome and scope. Ask only about
    unresolved choices that affect the work. These steps have not been approved for execution.
    """
  end

  defp proposed_steps(_spec), do: ""

  defp draft(spec) do
    """
    Plan this team effort. Investigate with read-only tools. Do not delegate, start teammates,
    run commands or change files while planning.

    #{objective(spec)}
    #{proposed_steps(spec)}
    Restate the goal and how you will know it is met. Check relevant files and existing work.
    Ask the person about material ambiguities before proposing a plan.
    Save the proposed assignments with todo. Include each owner's scope, disjoint writer paths,
    dependencies, coordination, integration and verification. Keep execution tasks pending.
    Use descriptive titles with todo set, or todo create and update for owners and dependencies.
    Show assumptions, risks and the intended checks. Stop for human approval.
    """
  end

  # Model-authored task titles can contain @file references. Keep them
  # in the request-local plan projection, away from prompt expansion.
  defp execute(spec, revision) do
    dispatch =
      if spec.mode == "swarm",
        do: "Offer independent tasks for peers to claim and resolve any unclaimed work.",
        else: "Assign scoped work directly to the selected specialists."

    """
    Lead the team and execute human-approved plan revision #{revision} within current host permissions.

    #{objective(spec)}
    Follow the saved plan. For progress, use todo update with the current revision, task id
    and status. Get the latest revision from todo list. Preserve titles, owners and dependencies.
    Manage staffing, handoffs and progress yourself with the team tool. #{dispatch}
    Check the actual mode and model in each launch receipt before relying on a choice.
    Share evidence and blockers through direct messages and topics. Check dependencies before
    dispatch. For isolated writers, review patches and integrate only accepted work in scope.
    Verify the result against the success criteria and update todo as work finishes.
    Explain unresolved gaps. Ask for a new review if the obligations need to change.
    """
  end
end
