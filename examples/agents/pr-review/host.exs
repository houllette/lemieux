defmodule PullRequestReview do
  @moduledoc "Prepares GitHub writes for a saved review that a person has approved."

  alias Lemieux.Agent.Definition
  alias Lemieux.Contract
  alias Lemieux.Store

  @type request :: %{id: String.t(), repo: String.t(), number: pos_integer(), head: String.t()}
  @type job :: %{
          id: String.t(),
          repo: String.t(),
          number: pos_integer(),
          revision: revision(),
          session_id: String.t()
        }

  defguardp identifier(value) when is_binary(value) and byte_size(value) > 0

  @type revision :: %{head: String.t(), diff_sha256: String.t()}

  @doc "Binds the head and the exact submitted diff, including changes from retargeting."
  @spec revision(head :: String.t(), diff :: binary()) :: revision()
  def revision(head, diff) when identifier(head) and is_binary(diff) do
    %{head: head, diff_sha256: Contract.sha256(diff)}
  end

  @doc "Records which job submitted these bytes before any prompt policy runs."
  @spec run(
          definition :: Definition.t(),
          request :: request(),
          diff :: binary(),
          opts :: keyword()
        ) ::
          {:ok, job()} | {:error, term()}
  def run(definition, %{id: id, repo: repo, number: number, head: head}, diff, opts)
      when identifier(id) and identifier(repo) and is_integer(number) and number > 0 do
    job = %{id: id, repo: repo, number: number, revision: revision(head, diff)}
    ids = correlations(job)
    opts = Keyword.update(opts, :correlation_ids, ids, &Map.merge(&1, ids))

    with {:ok, run} <- Definition.run(definition, diff, opts),
         do: {:ok, Map.put(job, :session_id, run.session_id)}
  end

  # Recompute from the host record at approval and publication. The stored
  # prompt may be redacted, and two PRs can have byte-identical diffs.
  defp correlations(job) do
    %{"review" => Contract.digest(Map.take(job, [:id, :repo, :number, :revision]))}
  end

  @doc "Reads the review for the approval screen and again before publication."
  @spec review(definition :: Definition.t(), store :: Store.t(), job :: job()) ::
          {:ok, map()} | {:error, term()}
  def review(definition, store, job) do
    with {:ok, %{structured_result: %{"value" => review}}} <-
           Definition.read_result(definition, store, job.session_id,
             correlation_ids: correlations(job)
           ),
         do: {:ok, review}
  end

  @doc "Returns actions only while the approved job's revision is current."
  @spec actions(
          definition :: Definition.t(),
          store :: Store.t(),
          job :: job(),
          decision :: map(),
          current_revision :: revision()
        ) :: {:ok, [map()]} | {:error, term()}
  def actions(
        definition,
        store,
        %{id: job_id, repo: repo, number: number, revision: revision, session_id: id} = job,
        %{status: :approved, job: job},
        %{head: head, diff_sha256: digest} = revision
      )
      when identifier(job_id) and identifier(repo) and identifier(head) and identifier(id) and
             is_integer(number) and number > 0 and is_binary(digest) and byte_size(digest) == 64 do
    with {:ok, review} <- review(definition, store, job) do
      {:ok,
       [
         %{operation: :comment, repo: repo, number: number, body: comment(review)},
         %{operation: :label, repo: repo, number: number, label: "agent-reviewed"}
       ]}
    end
  end

  def actions(_definition, _store, _job, _decision, _head), do: {:error, :approval_required}

  defp comment(%{"summary" => summary, "findings" => findings}) do
    details =
      Enum.map(findings, fn finding ->
        location = "#{finding["severity"]} #{finding["file"]}:#{finding["line"]}"
        Enum.join([location, finding["explanation"] | finding["evidence"]], "\n")
      end)

    # Indenting every line keeps review text, including repository-supplied
    # Markdown in an evidence excerpt, inside a GitHub code block.
    lines = [summary | details] |> Enum.join("\n\n") |> String.split(~r/\R/u)
    "Lemieux review\n\n" <> Enum.map_join(lines, "\n", &("    " <> &1))
  end
end
