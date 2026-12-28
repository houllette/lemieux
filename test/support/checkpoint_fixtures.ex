defmodule LemieuxTest.CheckpointFixtures do
  @moduledoc false

  alias LemieuxTest.GitFixture
  alias LemieuxTest.Paths
  alias LemieuxTest.SessionFixtures

  @spec workspace(context :: map()) :: map()
  def workspace(%{tmp_dir: dir} = context), do: workspace(context, Paths.directory!(dir, "work"))

  @spec workspace(context :: map(), work :: Path.t()) :: map()
  def workspace(%{tmp_dir: dir}, work) do
    %{
      work: work,
      store: Path.join(dir, "checkpoints"),
      ctx: %{cwd: work, session_id: "s1", call_id: "c1", environment: Lemieux.Environment.local()}
    }
  end

  @spec repository(context :: map()) :: map()
  def repository(%{tmp_dir: dir} = context) do
    dir
    |> Path.join("sessions")
    |> SessionFixtures.runtime()
    |> Map.merge(%{
      work: GitFixture.checkout(context, "work"),
      checkpoints: Path.join(dir, "checkpoints")
    })
  end
end
