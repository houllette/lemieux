defmodule Lemieux.CLI.Learning.LessonBundle do
  @moduledoc false

  alias Lemieux.Contract
  alias Lemieux.Evidence.ArtifactReference
  alias Lemieux.Learning.Experience.Bundle

  @typep source :: %{
           id: String.t(),
           plan: String.t(),
           raw: String.t(),
           finding: String.t(),
           artifact: String.t(),
           path: Path.t()
         }

  @doc "Binds a single finding and its artifact to the same task observation."
  @spec new(reference :: ArtifactReference.t(), task_id :: String.t(), source :: source()) ::
          {:ok, Bundle.t()} | {:error, term()}
  def new(reference, task_id, source) do
    scope = reference.scope
    evidence = ArtifactReference.to_map(reference)

    Bundle.new(%{
      "id" => source.id,
      "scope" => scope,
      "plan" => %{"id" => source.plan, "sha256" => Contract.sha256(source.plan), "scope" => scope},
      "seeds" => [],
      "candidates" => [],
      "evaluations" => [],
      "exposures" => [],
      "raw" => [
        %{"id" => source.raw, "scope" => scope, "case_id" => task_id, "reference" => evidence}
      ],
      "derived" => [
        %{"id" => source.finding, "scope" => scope, "source_references" => [source.raw]}
      ],
      "artifacts" => [
        %{
          "id" => source.artifact,
          "scope" => scope,
          "path" => source.path,
          "reference" => evidence
        }
      ]
    })
  end
end
