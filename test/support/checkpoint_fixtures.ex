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

  @spec checkout(context :: map()) :: map()
  def checkout(%{tmp_dir: dir} = context) do
    work = GitFixture.checkout(context, "work")

    %{
      work: work,
      store: Path.join(dir, "checkpoints"),
      ctx: %{cwd: work, session_id: "s1", call_id: "c1"}
    }
  end

  @spec command_edit(store :: Path.t(), ctx :: map(), name :: Path.t(), text :: String.t()) :: :ok
  def command_edit(store, ctx, name, text) do
    {:ok, _turn} = Lemieux.Checkpoint.begin_turn(store, ctx.session_id)
    :ok = Lemieux.Checkpoint.snapshot(store, ctx, :before)
    Paths.write(ctx.cwd, name, text)
    :ok = Lemieux.Checkpoint.snapshot(store, ctx, :after)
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
