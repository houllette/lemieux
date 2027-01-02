defmodule Lemieux.Conversation.Command.Plan do
  @moduledoc """
  `/plan [TOPIC | show | approve | edit TOPIC | export PATH | end]`.

  The person approves a concrete stored revision. Starting or editing a plan
  restricts tools before the prompt is submitted; ending planning does not
  approve it. Export is an explicit host file write, confined to the workspace.
  """
  @behaviour Lemieux.Conversation.Command

  alias Lemieux.CLI.TeamPlan
  alias Lemieux.Conversation.Command
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Environment
  alias Lemieux.Extensions.Planning
  alias Lemieux.Extensions.Workflow

  @impl true
  def spec,
    do: %{
      guide: %{
        label: "Plan in read-only chat",
        group: "Planning",
        intent: :act,
        note:
          "Start a read-only conversation with the model or inspect the current draft. Use F5 to review it before approval.",
        syntax: "[TOPIC | show | edit TEXT | approve | export PATH | end]",
        example: "show"
      },
      name: "plan",
      description: "start a planning conversation or review the current draft",
      accepts_arguments?: true,
      action: {:plan, ""}
    }

  @impl true
  def parse(_arguments, %{busy?: true}), do: Command.wait()
  def parse(arguments, _conversation), do: [{:plan, String.trim(arguments)}]

  @impl true
  def perform(acc, %Dispatch{session: nil} = host, _effect),
    do: Dispatch.say(acc, host, "no session is running")

  def perform(acc, host, {:plan, arguments}) do
    Dispatch.run(acc, host, fn -> action(host, arguments) end)
  end

  defp action(%{session: session} = host, "") do
    case TeamPlan.review(session) do
      {:ok, %{summary: ""}} -> waiting_for_draft()
      {:ok, _} -> {:team_review, session, :open}
      :none -> start_or_inspect(host)
      error -> failed(error)
    end
  end

  defp action(host, "show"), do: inspect_plan(host)

  # A command can be queued before the lead saves a draft or supplied as
  # a startup prompt on resume. Only the screen showing the actual draft
  # can bind approval to the revision the person has seen.
  defp action(%{session: session}, "approve") do
    case TeamPlan.review(session) do
      {:ok, %{summary: ""}} -> waiting_for_draft()
      {:ok, _} -> {:team_review, session, :open}
      :none -> approve(session)
      error -> failed(error)
    end
  end

  defp action(%{session: session}, "end") do
    case Workflow.leave(session, :plan) do
      {:error, :inactive} ->
        {:said, "No active plan. Start one with /plan."}

      {:ok, %{value: %{"required_plan" => _}}} ->
        {:said, "Planning ended. Use /plan edit with your instructions to draft a new team plan."}

      {:ok, _document} ->
        {:said, "planning ended without approval"}

      error ->
        failed(error)
    end
  end

  # A missing operand is a request for syntax. Falling through to topic
  # discovery would start a model turn and switch the tool policy.
  defp action(_host, "edit"), do: {:said, "Use /plan edit TEXT to describe a revision."}
  defp action(_host, "export"), do: {:said, "Use /plan export PATH to save the current draft."}

  defp action(%{session: session} = host, "export " <> path) do
    path = String.trim(path)

    with {:ok, workflow} <- Workflow.read(session),
         {:ok, plan} <- Planning.read(session),
         true <- Workflow.current_draft?(workflow.value, plan.revision),
         {:ok, _effect} <-
           Environment.write_file(
             Dispatch.environment(host),
             Dispatch.cwd(host),
             path,
             "# Plan\n\n" <> Planning.summary(plan) <> "\n"
           ) do
      {:said, "exported plan revision #{plan.revision} to #{path}"}
    else
      false -> {:said, "No draft to export yet. Continue planning in chat."}
      error -> failed(error)
    end
  end

  # Feedback is data. Recursively dispatching "edit approve" would approve
  # the previous draft instead of asking for a revision.
  defp action(%{session: session}, "edit " <> topic),
    do: propose(session, String.trim(topic), :revise)

  defp action(%{session: session}, topic), do: propose(session, topic, :start)

  defp propose(session, topic, intent) do
    case TeamPlan.revise(session, topic) do
      {:ok, prompt} -> {:team_review, session, {:revision_prompt, prompt}}
      {:error, :not_team_plan} -> draft(session, topic, intent)
      error -> failed(error)
    end
  end

  defp waiting_for_draft do
    {:said, "No new team draft to approve. Use /plan edit with instructions for the lead."}
  end

  defp start_or_inspect(%{session: session} = host) do
    case Workflow.read(session) do
      {:ok, %{value: %{"required_plan" => _}}} -> inspect_plan(host)
      {:ok, %{value: %{"phase" => "planning"} = workflow}} -> resume_or_inspect(host, workflow)
      {:ok, _} -> draft(session, nil, :start)
      error -> failed(error)
    end
  end

  # Earlier terminal versions could save a topic without submitting its
  # prompt. A bare /plan lets those sessions pick up where they stopped.
  defp resume_or_inspect(%{session: session} = host, workflow) do
    case Planning.read(session) do
      {:ok, %{revision: 0}} -> draft(session, workflow["topic"], :start)
      {:ok, plan} -> show(host, workflow, plan)
      error -> failed(error)
    end
  end

  defp inspect_plan(%{session: session} = host) do
    with {:ok, workflow} <- Workflow.read(session), {:ok, plan} <- Planning.read(session) do
      show(host, workflow.value, plan)
    else
      error -> failed(error)
    end
  end

  defp show(host, %{"phase" => phase} = workflow, plan) do
    body = describe_plan(workflow, plan)

    title =
      case phase do
        "planning" -> "Read-only planning"
        "review" -> "Reviewing changes"
        other -> String.capitalize(other)
      end

    Dispatch.said(host, "plan: #{phase}\n" <> body, title <> "\n" <> body)
  end

  defp describe_plan(%{"required_plan" => _}, plan), do: Planning.summary(plan)

  defp describe_plan(%{"phase" => "planning"} = workflow, plan) do
    if plan.revision > 0 and Workflow.current_draft?(workflow, plan.revision) do
      approval = if Planning.tasks(plan.value) == [], do: "", else: "/plan approve to execute · "

      Planning.summary(plan) <>
        "\nReply to revise · " <> approval <> "/team for setup · /plan end to leave"
    else
      topic = if workflow["topic"], do: "Topic: #{workflow["topic"]}\n", else: ""

      topic <>
        "No draft saved yet. Reply to continue, /plan edit TOPIC to revise, or /plan end to leave."
    end
  end

  defp describe_plan(_workflow, %{value: %{"tasks" => []} = value})
       when not is_map_key(value, "brief"),
       do: "No tasks saved yet. Use /plan to start planning."

  defp describe_plan(_workflow, plan), do: Planning.summary(plan)

  defp approve(session) do
    with {:ok, plan} <- Planning.read(session),
         {:ok, _workflow} <- Workflow.approve(session, plan.revision) do
      {:send_prompt,
       "Execute this human-approved plan under the current host permissions:\n" <>
         Planning.summary(plan), "approved plan revision #{plan.revision}"}
    else
      {:error, :no_plan_to_approve} ->
        {:said, "No draft to approve. Keep chatting and ask for concrete steps."}

      error ->
        failed(error)
    end
  end

  defp draft(session, topic, intent) do
    details = if topic, do: %{"discovery" => true, "topic" => topic}, else: %{"discovery" => true}

    with {:ok, prompt} <- kickoff(session, topic, intent),
         {:ok, _document} <- Workflow.enter(session, "planning", details) do
      {:send_prompt, prompt,
       "Planning · read-only · reply to refine the goal · F5 inspect · /plan end to leave"}
    else
      error -> failed(error)
    end
  end

  defp kickoff(_session, nil, :start) do
    {:ok,
     "Start a new planning conversation. Ask me what outcome I want and wait for my answer. " <>
       "If the conversation suggests a goal, check it with me first. Do not assume an earlier task list is the goal."}
  end

  defp kickoff(_session, topic, :start),
    do: {:ok, "Help me clarify the outcome and shape a plan together.\n\n" <> topic}

  defp kickoff(session, feedback, :revise) do
    with {:ok, previous} <- Planning.read(session) do
      {:ok,
       "Revise this draft with me using todo set.\n" <>
         Planning.summary(previous) <>
         "\n\nMy feedback\n" <> feedback}
    end
  end

  defp failed(error), do: {:said, "could not change plan: #{inspect(error)}"}
end
