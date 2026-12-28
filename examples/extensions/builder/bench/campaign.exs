defmodule LemieuxBuilderBench.Campaign do
  @moduledoc false

  alias Lemieux.Extension.Profile
  alias Lemieux.Learning.Extension.Tree

  # Reopening verifies the original snapshot. Use a new directory for new inputs.
  @spec prepare(root :: Path.t(), create :: (-> [String.t()])) :: [String.t()]
  def prepare(root, create) do
    case File.mkdir(root) do
      :ok ->
        ids = create.()
        {:ok, _} = Tree.seal(root, "inputs.json", %{"case_ids" => ids})
        ids

      {:error, :eexist} ->
        {:ok, receipt} = Tree.read(Path.join(root, "inputs.json"))
        {:ok, verified} = Tree.verify(root, "inputs.json", receipt["sha256"])
        verified["case_ids"]
    end
  end

  @spec write_suite(
          root :: Path.t(),
          ids :: [String.t()],
          cluster :: (String.t() -> String.t()),
          grader :: Path.t(),
          args :: [String.t()]
        ) :: Path.t()
  def write_suite(root, ids, cluster, grader, args) do
    inputs = Path.join(root, "inputs")
    command = ["elixir", "--erl", "+S 2:2", grader, "{cwd}", "{task_id}", inputs] ++ args

    tasks =
      for id <- ids do
        %{
          "id" => id,
          "prompt" => "Read brief.txt and carry out its instructions.",
          "cwd" => Path.join(inputs, id),
          "timeout_ms" => 180_000,
          "metadata" => %{"cluster_id" => cluster.(id), "exposure" => "development"},
          "grader" => %{"command" => command}
        }
      end

    suite = Path.join(root, "suite.json")
    File.write!(suite, JSON.encode!(%{"version" => 1, "tasks" => tasks}))
    suite
  end

  @spec config(
          root :: Path.t(),
          suite :: Path.t(),
          provider :: Lemieux.Provider.t(),
          profiles :: [{String.t(), map()}],
          max_attempts :: pos_integer()
        ) :: keyword()
  def config(root, suite, provider, profiles, max_attempts) do
    agents =
      for {name, profile} <- profiles do
        {name, Lemieux.Learning.Builder,
         fn ->
           {:ok, opts, _} = Profile.configure(profile, provider: provider)
           opts
         end}
      end

    [
      suite: suite,
      workbench_dir: Path.join(root, "workbench"),
      execution: :live,
      search_provider: provider,
      agents: agents,
      benchmark_options: [
        repetitions: 2,
        max_concurrency: 2,
        usage_mode: :quota,
        max_attempts: max_attempts,
        max_requests_per_attempt: 12
      ]
    ]
  end
end
