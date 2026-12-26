defmodule LemieuxTest.ProjectSearchFixtures do
  @moduledoc false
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
    path = Path.join(tmp, "personal.json")
    File.write!(path, JSON.encode!(settings()))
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

  defp add(n, catalog, grant) do
    text = if n == 1, do: "Use quartz for press exports.", else: "Deploy service #{n}."
    attrs = %{id: "item-#{n}", task: "job-#{n}", tags: ["tag-#{n}"]}
    {:ok, record} = Event.build(grant, attrs, [source(text, n)])
    {:ok, next} = Catalog.change(catalog, {:put, record}, 512)
    next
  end
end
