defmodule Lemieux.Extensions.Planning.Tool do
  @moduledoc """
  The optional `todo` tool.

  `set` restates the whole list and needs no revision; the fine-grained
  actions commit against the revision `list` returned. See
  `Lemieux.Extensions.Planning` for why both exist.

  Parallel-safe, and serialized only against other `todo` calls: the plan is
  session state rather than a file, so a plan update may share a wave with
  reads and commands, while two plan writes in one wave take turns on the
  `lemieux.plan` resource instead of racing each other's revision.
  """
  @behaviour Lemieux.Tool

  alias Lemieux.Extensions.Planning
  alias Lemieux.Extensions.Planning.Brief
  alias Lemieux.Extensions.Workflow
  alias Lemieux.Tool.Result

  @impl true
  def name, do: "todo"

  # The first sentence ties stopping to the plan. `Lemieux.Extensions.Continuation`
  # can only send a model back to a plan it wrote, and in live runs
  # (2026-10-07) models kept one when the prompt asked for it, which a long
  # task's prompt usually does not. Unmeasured, like the prompt's own
  # "keep working" line. The exception is there because harness wording that
  # named no exception carried models past a person's "stop after this".
  @impl true
  def description,
    do:
      "Keep a plan for multi-step work, and finish its tasks before you end your turn " <>
        "unless the person asked you to stop sooner or you are planning for approval. " <>
        "During execution, a plan with open tasks says the work is not done. " <>
        "In collaborative planning, save the outcome in brief and leave proposed tasks pending. " <>
        "Choose useful granularity from the work, with no fixed task count. " <>
        "Treat the initial plan as provisional: after discovery, add, split, remove or " <>
        "revise tasks to reflect concrete obligations you uncovered, rather than only " <>
        "advancing the original statuses. Avoid trivial steps and needless plan churn. " <>
        "Use `new` with tasks for unrelated work; do not carry completed tasks " <>
        "from a previous request into a fresh plan. Use `set` to continue or append to the same work. Send the whole list with action `set` whenever it " <>
        "changes — each task a title and a status (pending, in_progress, completed) — and " <>
        "Optionally group a parent task with subtasks (one level); parents derive status from children. " <>
        "keep the task you are working on in_progress. `list` shows the plan. Completed means " <>
        "you report it done, not that anything verified it. The create, update, reopen and " <>
        "delete actions edit single tasks and need the revision `list` returned."

  @impl true
  def parallel_safe?, do: true

  @impl true
  def schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["action"],
      "properties" => %{
        "action" => %{"type" => "string", "enum" => ~w(new set list create update reopen delete)},
        "brief" => Brief.schema(),
        "tasks" => %{
          "type" => "array",
          "description" => "For new or set: the complete plan, in order.",
          "items" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["title", "status"],
            "properties" => %{
              "title" => %{"type" => "string"},
              "status" => %{"type" => "string", "enum" => ~w(pending in_progress completed)},
              "id" => %{"type" => "string", "description" => "Keep an existing task's id."},
              "subtasks" => %{
                "type" => "array",
                "maxItems" => 63,
                "items" => %{
                  "type" => "object",
                  "additionalProperties" => false,
                  "required" => ["title", "status"],
                  "properties" => %{
                    "title" => %{"type" => "string"},
                    "id" => %{"type" => "string"},
                    "status" => %{"type" => "string", "enum" => ~w(pending in_progress completed)}
                  }
                }
              }
            }
          }
        },
        "revision" => %{"type" => "integer", "minimum" => 0},
        "id" => %{"type" => "string"},
        "title" => %{"type" => "string"},
        "reason" => %{"type" => "string"},
        "owner" => %{"type" => "string"},
        "parent_id" => %{
          "type" => "string",
          "description" => "Optional root task id for create or update."
        },
        "status" => %{"type" => "string", "enum" => ~w(pending in_progress completed)},
        "depends_on" => %{"type" => "array", "items" => %{"type" => "string"}},
        "evidence" => %{"type" => "array", "items" => %{"type" => "string"}}
      }
    }
  end

  # A session-only write needs no approval by default.
  @impl true
  def metadata,
    do: %{
      effects: %{class: "write", resource_types: ["session_plan"]},
      policy: %{approval: "never"},
      runtime: %{concurrency: %{class: "resource", resource_key: Planning.namespace()}}
    }

  @impl true
  def run(%{"action" => "list"}, context),
    do: result(Planning.read(context.session), context.session)

  def run(%{"action" => action, "tasks" => tasks} = command, context)
      when action in ~w(new set) and is_list(tasks),
      do: result(Planning.replace(context.session, command), context.session)

  def run(%{"action" => "new"}, _context),
    do: {:error, "new needs tasks: the fresh plan as a list of titles and statuses"}

  def run(%{"action" => "set"}, _context),
    do: {:error, "set needs tasks: the complete plan as a list of titles and statuses"}

  def run(%{"revision" => revision} = command, context)
      when is_integer(revision) and revision >= 0,
      do: result(Planning.update(context.session, revision, command), context.session)

  def run(_args, _context),
    do:
      {:error,
       "use set with the whole list, or give the revision from list for a single-task change"}

  defp result({:ok, document}, session) do
    # A brief survives approval. Record the phase with the receipt so that
    # replay can tell a proposal from the same steps awaiting execution.
    draft =
      match?(
        {:ok, %{value: %{"phase" => "planning", "discovery" => true}}},
        Workflow.read(session)
      )

    data = %{"revision" => document.revision, "plan" => document.value, "draft" => draft}
    {:ok, Result.new(Planning.summary(document), structured_content: data)}
  end

  defp result({:error, reason}, _session), do: {:error, "plan unchanged: #{inspect(reason)}"}
end
