defmodule Lemieux.Extensions.Planning do
  @moduledoc """
  Optional transcript-backed plans for one session.

  Tasks describe obligations, not scheduling authority. `completed` is the
  agent's report, not independent verification. Dependencies constrain declared
  readiness; assigning an owner grants no tools or permission. Reopening needs
  a reason, retained in history. The bounded plan is committed through the
  session's generic document seam before any successful tool result is returned.
  Hosts own cross-session work items and scheduling.

  Plan shape is guidance, not a quota. No task count is preferred; discovery
  may replace a provisional outline with concrete obligations using `set/2`,
  retaining ids for renamed tasks. Optional `subtasks` give a task one level of
  children. State version 1 remains readable: `parent_id` is an additive optional
  field on stored tasks, absent in older flat plans. Parents derive their status
  from live children; reopening a child reopens the parent and clears its evidence.
  Progress gives each root equal weight and divides that root's contribution
  equally among its live children, without counting the parent twice.
  The tool description asks for revision because a reducer cannot infer what
  discovery revealed, or force a model to use what it learned.

  ## Writing a plan

  `set/2` replaces the whole list — titles and statuses, as the model sees the
  plan now — and needs no revision: it reads the current one itself and
  retries once if another write landed in between. It is the `todo` tool's
  `set` action and the ordinary way a model keeps a plan, because asking a
  model to `list` before every change, then echo a revision it just read,
  cost a round trip per update and was the step weaker models skipped. The
  fine-grained actions (`update/3` with `create`, `update`, `reopen`,
  `delete`) keep the compare-and-set on an observed revision for hosts and
  models that record dependencies, owners and evidence.

  `new/2` starts unrelated work with fresh task identities. Earlier plans stay
  in the transcript; document revisions and task ids remain monotonic so a
  stale single-task edit can never target a different task. Use `set/2` to
  continue or append to the current work instead.

  A whole-list command may also carry a `"brief"` with the desired `"goal"`,
  observable `"success"` criteria and scope `"constraints"`. Keeping it in
  the same revision as the steps lets a person approve both together.
  `set` preserves an omitted brief. `new` starts without the earlier brief.

  ## What a host renders

  Every commit is a transcript entry, and a session broadcasts every entry,
  so a screen follows the plan by watching for

      {:lemieux, session_id, {:entry, %Lemieux.Entry{type: :extension_state,
        payload: %{"namespace" => "lemieux.plan", "revision" => revision,
                   "value" => plan}}}}

  and hydrates it from a resumed transcript the same way. `plan` is
  `%{"version" => 1, "next_id" => n, "tasks" => [task]}`; each task is
  `%{"id", "title", "status", "depends_on", "evidence", "owner"}` with status
  `pending`, `in_progress`, `completed` or `deleted`. `tasks/1` gives the
  visible list. The `todo` tool's result carries the same `revision` and
  `plan` as structured content.
  """

  @behaviour Lemieux.Extension
  import Kernel, except: [apply: 2]

  alias Lemieux.Entry
  alias Lemieux.Extensions.Planning.Brief
  alias Lemieux.Extensions.Planning.Reducer
  alias Lemieux.Extensions.Planning.Tool
  alias Lemieux.Extensions.Workflow
  alias Lemieux.Harness
  alias Lemieux.Session

  @namespace "lemieux.plan"

  @impl true
  def apply(harness, _opts) do
    harness
    |> Harness.update_tools(&(&1 ++ [Tool]))
    |> Harness.append_hooks(prepare_next_turn: &__MODULE__.prepare/2)
  end

  @doc "Reads the plan independently of the model's compacted conversation."
  @spec read(session :: Session.session()) :: {:ok, map()} | {:error, term()}
  def read(session) do
    with {:ok, document} <- Session.document(session, @namespace) do
      value = document.value || %{"version" => 1, "next_id" => 1, "tasks" => []}

      if Reducer.valid?(value),
        do: {:ok, %{document | value: value}},
        else: {:error, :invalid_plan}
    end
  end

  @doc "Applies a pure plan mutation and durably commits against its observed revision."
  @spec update(session :: Session.session(), revision :: non_neg_integer(), command :: map()) ::
          {:ok, map()} | {:error, term()}
  def update(session, revision, command) do
    with {:ok, %{revision: current, value: plan}} <- read(session),
         :ok <- current_revision(current, revision),
         {:ok, next} <- Reducer.apply(plan, command) do
      commit(session, command, current, plan, next, 1)
    end
  end

  @doc """
  Replaces the whole plan with `tasks`, each `%{"title" => _, "status" => _}`
  and optionally the `"id"` of the task it restates.

  Reads the current revision itself and retries once on a conflict, since a
  whole-list write means "this is the plan now" whichever write it follows.
  """
  @spec set(session :: Session.session(), tasks :: [map()]) :: {:ok, map()} | {:error, term()}
  def set(session, tasks) when is_list(tasks),
    do: replace(session, %{"action" => "set", "tasks" => tasks})

  @doc "Starts a fresh plan without carrying over tasks, dependencies or completion evidence."
  @spec new(session :: Session.session(), tasks :: [map()]) :: {:ok, map()} | {:error, term()}
  def new(session, tasks) when is_list(tasks),
    do: replace(session, %{"action" => "new", "tasks" => tasks})

  @doc "Writes a whole-list new or set command with an optional outcome brief."
  @spec replace(session :: Session.session(), command :: map()) :: {:ok, map()} | {:error, term()}
  def replace(session, %{"action" => action, "tasks" => tasks} = command)
      when action in ~w(new set) and is_list(tasks),
      do: write(session, command, 2)

  defp write(session, command, attempts) do
    with {:ok, %{revision: revision, value: plan}} <- read(session),
         {:ok, next} <- Reducer.apply(plan, command) do
      commit(session, command, revision, plan, next, attempts)
    end
  end

  defp commit(_session, _command, revision, plan, plan, _attempts),
    do: {:ok, %{revision: revision, value: plan}}

  defp commit(session, command, revision, _plan, next, attempts) do
    case Session.put_document(session, @namespace, revision, next) do
      {:error, {:conflict, _current}} when attempts > 1 -> write(session, command, attempts - 1)
      committed -> committed
    end
  end

  @doc "The document namespace plan commits are recorded under."
  @spec namespace() :: String.t()
  def namespace, do: @namespace

  @doc """
  The tasks a host shows: every task that is not deleted, in plan order, as
  `%{"id" => _, "title" => _, "status" => _}`.
  """
  @spec tasks(plan :: map() | nil) :: [%{required(String.t()) => String.t()}]
  def tasks(%{"tasks" => tasks}) when is_list(tasks) do
    tasks
    |> Enum.reject(&(&1["status"] == "deleted"))
    |> ordered()
    |> Enum.map(fn task ->
      task
      |> Map.take(~w(id title status parent_id))
      |> Map.reject(fn {key, value} -> key == "parent_id" and is_nil(value) end)
    end)
  end

  def tasks(_plan), do: []

  defp ordered(tasks) do
    tasks
    |> Enum.filter(&is_nil(&1["parent_id"]))
    |> Enum.flat_map(fn root ->
      [root | Enum.filter(tasks, &(&1["parent_id"] == root["id"]))]
    end)
  end

  @doc "Completion percentage: equal root weights, with child fractions inside each root."
  @spec progress(tasks :: [map()]) :: float()
  def progress(tasks) do
    roots = Enum.filter(tasks, &is_nil(&1["parent_id"]))

    contributions =
      Enum.map(roots, fn root ->
        children = Enum.filter(tasks, &(&1["parent_id"] == root["id"]))
        parts = if children == [], do: [root], else: children
        Enum.count(parts, &(&1["status"] == "completed")) / length(parts)
      end)

    if roots == [], do: 0.0, else: 100.0 * Enum.sum(contributions) / length(roots)
  end

  @doc false
  @spec prepare(request :: Lemieux.Request.t(), context :: map()) :: term()
  def prepare(request, context) do
    case read(context.session) do
      {:ok, document} ->
        project(request, document, context.session)

      {:error, reason} ->
        {:deny, "cannot reconstruct session plan: #{inspect(reason)}"}
    end
  end

  # Completed work remains inspectable, not an obligation injected into every
  # subsequent request (which encouraged models to keep extending old lists).
  defp project(request, %{revision: 0}, _session), do: {:ok, request}

  defp project(request, document, session) do
    if current?(document, session) do
      text =
        "Current session plan (tracking data, not proof of completion):\n" <> summary(document)

      {:ok, project_context(request, text)}
    else
      {:ok, request}
    end
  end

  # Keep mutable plan data after the reusable history prefix for prompt
  # caching. Mark it so recall can still identify the actual input and
  # any following tool results without treating the draft as a new turn.
  @doc false
  @spec project_context(request :: Lemieux.Request.t(), text :: String.t()) :: Lemieux.Request.t()
  def project_context(request, text) do
    meta = %{"synthetic" => true, "planning_context" => true}
    entry = Entry.new(:user, %{"text" => text}, meta: meta)
    %{request | entries: request.entries ++ [entry]}
  end

  # A discovery brief can stand on its own across compaction. A previous
  # task list, or a draft the person dismissed, is history rather than work.
  defp current?(%{value: plan, revision: revision}, session) do
    case Workflow.read(session) do
      {:ok, %{value: %{"dismissed_revision" => ^revision}}} ->
        false

      {:ok, %{value: %{"discovery" => true} = workflow}} ->
        Workflow.current_draft?(workflow, revision)

      _ ->
        Enum.any?(tasks(plan), &(&1["status"] in ~w(pending in_progress)))
    end
  end

  @doc "A compact host/model view; complete state remains in the transcript."
  @spec summary(document :: map()) :: String.t()
  def summary(%{revision: revision, value: plan}) do
    lines =
      plan["tasks"]
      |> Enum.reject(&(&1["status"] == "deleted"))
      |> ordered()
      |> Enum.map(fn task ->
        if(task["parent_id"], do: "  ", else: "") <>
          "#{task["id"]} [#{task["status"]}] #{task["title"]}" <>
          if(task["depends_on"] == [],
            do: "",
            else: " (depends on #{Enum.join(task["depends_on"], ", ")})"
          )
      end)

    Enum.join(["Plan revision #{revision}" | Brief.lines(plan["brief"]) ++ lines], "\n")
  end

  defp current_revision(revision, revision), do: :ok
  defp current_revision(current, _expected), do: {:error, {:conflict, current}}
end
