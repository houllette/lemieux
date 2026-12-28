defmodule LemieuxTest.WorkspaceFixtures do
  @moduledoc false

  alias Lemieux.Learning.Overlay

  @spec project_overlay(repo :: Path.t()) :: :ok | {:error, term()}
  def project_overlay(repo) do
    Overlay.export(
      %Overlay{system_suffix: "Learned: rerun the check.", qualification: "confirmed"},
      Path.join([repo, ".lmx", "harness.json"])
    )
  end

  @spec personal_overlay(personal :: Path.t()) :: :ok | {:error, term()}
  def personal_overlay(personal) do
    Overlay.export(
      %Overlay{
        tool_descriptions: %{"write" => "Write only inside the repository."},
        qualification: "confirmed"
      },
      Path.join(personal, "harness.json")
    )
  end
end
