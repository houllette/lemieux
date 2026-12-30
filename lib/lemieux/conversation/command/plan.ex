defmodule Lemieux.Conversation.Command.Plan do
  @moduledoc """
  `/plan [TOPIC | approve | edit TOPIC | export PATH | end]`.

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
      name: "plan",
      description: "inspect, draft, approve or export a plan",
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
    session = host.session
    context = %{cwd: Dispatch.cwd(host), environment: Dispatch.environment(host)}
    Dispatch.run(acc, host, fn -> action(session, context, arguments) end)
  end

  defp action(session, _cwd, "") do
    case TeamPlan.review(session) do
      {:ok, %{summary: ""}} -> waiting_for_draft()
      {:ok, _} -> {:team_review, session, :open}
      :none -> inspect_plan(session)
      error -> failed(error)
    end
  end

  # A command can be queued before the lead saves a draft or supplied as
  # a startup prompt on resume. Only the screen showing the actual draft
  # can bind approval to the revision the person has seen.
  defp action(session, _cwd, "approve") do
    case TeamPlan.review(session) do
      {:ok, %{summary: ""}} -> waiting_for_draft()
      {:ok, _} -> {:team_review, session, :open}
      :none -> approve(session)
      error -> failed(error)
    end
  end

  defp action(session, _cwd, "end") do
    case Workflow.enter(session, "idle") do
      {:ok, %{value: %{"required_plan" => _}}} ->
        {:said, "Planning ended. Use /plan edit with your instructions to draft a new team plan."}

      {:ok, _document} ->
        {:said, "planning ended; no plan was approved"}

      error ->
        failed(error)
    end
  end

  defp action(session, %{cwd: cwd, environment: environment}, "export " <> path) do
    path = String.trim(path)

    with {:ok, plan} <- Planning.read(session),
         {:ok, _effect} <-
           Environment.write_file(
             environment,
             cwd,
             path,
             "# Plan\n\n" <> Planning.summary(plan) <> "\n"
           ) do
      {:said, "exported plan revision #{plan.revision} to #{path}"}
    else
      error -> failed(error)
    end
  end

  # Wizard feedback is data. Recursively dispatching "edit approve" would
  # approve the previous draft instead of asking the lead to revise it.
  defp action(session, cwd, "edit " <> topic),
    do: propose(session, topic, fn -> action(session, cwd, topic) end)

  defp action(session, _cwd, topic), do: propose(session, topic, fn -> draft(session, topic) end)

  defp propose(session, topic, ordinary) do
    case TeamPlan.revise(session, topic) do
      {:ok, prompt} -> {:team_review, session, {:revision_prompt, prompt}}
      {:error, :not_team_plan} -> ordinary.()
      error -> failed(error)
    end
  end

  defp waiting_for_draft do
    {:said, "No new team draft to approve. Use /plan edit with instructions for the lead."}
  end

  defp inspect_plan(session) do
    with {:ok, workflow} <- Workflow.read(session), {:ok, plan} <- Planning.read(session) do
      {:said, "plan: #{workflow.value["phase"]}\n" <> Planning.summary(plan)}
    else
      error -> failed(error)
    end
  end

  defp approve(session) do
    with {:ok, _workflow} <- Workflow.approve(session), {:ok, plan} <- Planning.read(session) do
      {:send_prompt,
       "Execute this human-approved plan under the current host permissions:\n" <>
         Planning.summary(plan), "approved plan revision #{plan.revision}"}
    else
      error -> failed(error)
    end
  end

  defp draft(session, topic) do
    case Workflow.enter(session, "planning", %{"topic" => topic}) do
      {:ok, _document} ->
        {:send_prompt,
         "Investigate and draft a concrete plan for: #{topic}. Record tasks with todo. Stop for human approval before executing.",
         "planning: #{topic}"}

      error ->
        failed(error)
    end
  end

  defp failed(error), do: {:said, "could not change plan: #{inspect(error)}"}
end
