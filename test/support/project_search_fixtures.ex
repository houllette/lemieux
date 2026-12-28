defmodule LemieuxTest.ProjectSearchFixtures do
  @moduledoc false
  import ExUnit.Assertions
  alias Lemieux.CLI.{Config, ProjectMemory}
  alias Lemieux.CLI.ProjectMemory.{Encoder, Store}
  alias Lemieux.{Contract, Embeddings, Entry}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Memory.Episodes.{Catalog, Event, Journal}

  @spec settings() :: map()
  def settings, do: %{"memory_search" => %{"provider" => "ollama", "model" => "fixture:local"}}

  # Use the operator budget for functional checks, including the full
  # 640-source restart. Measurement scripts use the interactive default.
  @spec setup_search(context :: map()) :: map()
  def setup_search(context) do
    c = setup_index(context)
    put_in(c.encoder.timeout_ms, 10_000)
  end

  @spec setup_index(map()) :: map()
  def setup_index(%{tmp_dir: tmp}) do
    path = LemieuxTest.Paths.file!(tmp, "personal.json", JSON.encode!(settings()))
    {:ok, config} = Config.load(path)
    dir = Path.join(tmp, "workspace")
    {:ok, _} = ProjectMemory.configure(dir, true)
    {:ok, policy} = ProjectMemory.enrollment(dir)
    {:ok, operator} = ProjectMemory.operator(dir)
    {:ok, grant} = ProjectMemory.grant(operator, :operator, true)
    opts = [memory_encoder: factory(self())]
    encoder = Encoder.resolve(config, [], policy, opts)
    %{dir: dir, config: config, opts: opts, encoder: encoder, policy: policy, grant: grant}
  end

  @spec factory(owner :: pid()) :: function()
  def factory(owner) do
    fn model ->
      encoder =
        Embeddings.new("scripted:" <> model, fn intent, texts ->
          send(owner, {intent, texts})
          {:ok, Enum.map(texts, &vector/1)}
        end)

      {encoder, fn -> {:ok, Contract.sha256("weights")} end}
    end
  end

  @spec vector(text :: binary()) :: [integer()]
  def vector(text) do
    cond do
      String.contains?(text, ["quartz", "printing color"]) -> [2, 0, 0]
      String.contains?(text, ["letter", "sheet dimensions"]) -> [0, 3, 0]
      true -> [0, 0, 4]
    end
  end

  @spec source(text :: binary(), number :: pos_integer()) :: tuple()
  def source(text, number \\ 1) do
    at = DateTime.add(~U[2025-01-01 00:00:00Z], number)
    entry = Entry.new(:user, %{"text" => text}, at: at)
    {"origin-#{number}", entry, %{kind: :decision, excerpt: text}, number}
  end

  # Build the real bounded journal in one commit. Reopening it after each
  # fixture insertion would make setup quadratic under coverage.
  @spec seed(context :: map(), history :: pos_integer(), keys :: non_neg_integer()) :: :ok
  def seed(c, history, keys) do
    for n <- 1..keys//1 do
      text = if n == 1, do: "Use letter paper.", else: "Internal setting #{n}."
      {:ok, _} = Storage.set({:project, c.dir}, "rule.#{n}", text)
    end

    Store.locked(c.dir, fn journal, initial ->
      catalog = Enum.reduce(1..history, initial, &add(&1, &2, c.grant))
      {:ok, _} = Journal.commit(journal, initial, catalog)
      :ok
    end)
  end

  @spec seed_index(context :: map(), history :: pos_integer(), keys :: non_neg_integer()) ::
          tuple()
  def seed_index(c, history, keys) do
    :ok = seed(c, history, keys)
    ProjectMemory.Index.reconcile(c.encoder)
  end

  @spec replace_encoder(encoder :: Encoder.t(), fun :: function()) :: Encoder.t()
  def replace_encoder(encoder, fun) do
    %{encoder | embedder: Embeddings.new(encoder.embedder.id, fun)}
  end

  @spec suspend(c :: map(), intent :: atom(), action :: (Encoder.t() -> term())) ::
          {Task.t(), pid()}
  def suspend(c, intent, action) do
    paused = pausing_encoder(c.encoder, intent)
    job = Task.async(fn -> action.(paused) end)
    assert_receive {:encoding, worker, _}
    {job, worker}
  end

  @spec pausing_encoder(encoder :: Encoder.t(), intent :: atom()) :: Encoder.t()
  def pausing_encoder(encoder, intent) do
    owner = self()

    replace_encoder(encoder, fn ^intent, texts ->
      send(owner, {:encoding, self(), texts})

      receive do
        :resume -> {:ok, Enum.map(texts, &vector/1)}
      after
        :timer.minutes(1) -> {:error, :timeout}
      end
    end)
  end

  @spec resume_encoding(job :: Task.t(), worker :: pid()) :: term()
  def resume_encoding(job, worker) do
    send(worker, :resume)
    Task.await(job)
  end

  defp add(n, catalog, grant) do
    text = if n == 1, do: "Use quartz for press exports.", else: "Deploy service #{n}."
    attrs = %{id: "item-#{n}", task: "job-#{n}", tags: ["tag-#{n}"]}
    {:ok, record} = Event.build(grant, attrs, [source(text, n)])
    {:ok, next} = Catalog.change(catalog, {:put, record}, 512)
    next
  end
end
