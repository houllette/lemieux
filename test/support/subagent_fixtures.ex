defmodule LemieuxTest.SubagentFixtures do
  @moduledoc false

  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias Lemieux.Subagent.Definition
  alias Lemieux.Supervisor, as: Sup
  alias LemieuxTest.SessionFixtures

  @spec workspace(context :: %{tmp_dir: Path.t()}) :: map()
  def workspace(%{tmp_dir: cwd}) do
    %{runtime: runtime, store: store} = SessionFixtures.runtime(Path.join(cwd, "sessions"))
    context(runtime, store, cwd, [])
  end

  @spec parent_context(runtime :: atom(), cwd :: Path.t()) :: map()
  def parent_context(runtime, cwd) do
    context(runtime, JSONL.new(cwd), cwd,
      provider: Scripted.new([]),
      tools: [],
      model: "test:parent"
    )
  end

  defp context(runtime, store, cwd, extra) do
    opts = [supervisor: runtime, store: store, cwd: cwd, subscriber: self()] ++ extra
    %{runtime: runtime, store: store, opts: opts, admission: Sup.subagent_admission(runtime)}
  end

  @doc "Drains the positions a session published before an observed turn or group boundary."
  @spec last_context(id :: String.t()) :: Lemieux.Context.t() | nil
  def last_context(id), do: drain(id, nil)

  defp drain(id, last) do
    receive do
      {:lemieux, ^id, {:context, context}} -> drain(id, context)
    after
      0 -> last
    end
  end

  @spec definition(id :: String.t(), overrides :: keyword()) :: Definition.t()
  def definition(id, overrides \\ []) do
    Definition.new(
      Keyword.merge(
        [
          id: id,
          description: "Investigates #{id}",
          system_prompt: "Return concise sourced findings.",
          model: "test:child",
          tools: [Lemieux.Tools.Read],
          max_cost_usd: 0.1
        ],
        overrides
      )
    )
  end

  @spec answer_body(answer :: String.t()) :: String.t()
  def answer_body(answer) do
    JSON.encode!(%{
      "answer" => answer,
      "findings" => [],
      "artifacts" => [],
      "uncertainties" => [],
      "coverage" => %{"searched" => ["lib"], "skipped" => []}
    })
  end
end
