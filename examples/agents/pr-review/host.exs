defmodule PullRequestReview do
  @moduledoc "Prepares GitHub writes for a saved review that a person has approved."

  alias Lemieux.Agent.Definition
  alias Lemieux.Store

  @type job :: %{
          id: String.t(),
          repo: String.t(),
          number: pos_integer(),
          head: String.t(),
          session_id: String.t()
        }

  defguardp identifier(value) when is_binary(value) and byte_size(value) > 0

  @doc "Returns a comment and a label for the approved job while its head is current."
  @spec actions(
          definition :: Definition.t(),
          store :: Store.t(),
          job :: job(),
          decision :: map(),
          current_head :: String.t()
        ) :: {:ok, [map()]} | {:error, term()}
  def actions(
        definition,
        store,
        %{id: job_id, repo: repo, number: number, head: head, session_id: id} = job,
        %{status: :approved, job: job},
        head
      )
      when identifier(job_id) and identifier(repo) and identifier(head) and identifier(id) and
             is_integer(number) and number > 0 do
    with {:ok, %{structured_result: %{"value" => review}}} <-
           Definition.read_result(definition, store, id) do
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
