defmodule Lemieux.Memory.ReviewComparisonTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Memory, Store}
  alias Lemieux.Memory.Review
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir

  test "compare repeated versioned decisions with and without operator review", %{tmp_dir: dir} do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    store = Store.JSONL.new(Path.join(dir, "sessions"))

    sessions =
      for text <- ~w(amber quartz jade cedar blue violet) do
        provider = Scripted.new([Scripted.complete("acknowledged")])

        {:ok, run} =
          Lemieux.run(text,
            supervisor: __MODULE__,
            store: store,
            model: "test:scripted",
            provider: provider
          )

        {run.session_id, Enum.find(run.entries, &(&1.type == :user))}
      end

    plain = measure(dir, sessions, false)
    reviewed = measure(dir, sessions, true)
    assert %{correct: 1, stale: 5, approvals: 0, active: 6, withdrawn: 0} = plain
    assert %{correct: 6, stale: 0, approvals: 5, active: 1, withdrawn: 5} = reviewed

    if System.get_env("MEMORY_REPORT") == "1",
      do: IO.puts(JSON.encode!(%{plain: plain, reviewed: reviewed}))
  end

  defp measure(dir, sessions, review?) do
    {:ok, m} = Memory.new(directory: dir, scope: {:project, "reports-#{review?}"})

    outcomes =
      for {{_, source} = event, n} <- Enum.with_index(sessions, 1) do
        text = source.payload["text"]
        {:ok, _} = Memory.record(m, event, %{key: "release.v#{n}", excerpt: text})
        approvals = if review?, do: approve(m, source), else: 0
        # Same deliberately simple reader on both sides. Two matching keys
        # make this consumer sensitive to a stale first match.
        {:ok, [candidate | _]} = Memory.list(m)
        {:ok, [row]} = Memory.recall(m, [candidate["key"]])
        {row["excerpt"] == text, approvals}
      end

    {:ok, status} = Memory.status(m)
    correct = Enum.count(outcomes, &elem(&1, 0))
    path = Path.join([dir, Memory.scope(m), "*.json"])
    before = size(path)
    :ok = Memory.prune(m)

    %{
      correct: correct,
      stale: length(sessions) - correct,
      approvals: Enum.sum(Enum.map(outcomes, &elem(&1, 1))),
      active: status["active"],
      withdrawn: status["withdrawn"],
      bytes: before,
      pruned_record_bytes: size(path)
    }
  end

  defp approve(m, source) do
    # Compare the surviving decisions after each approval. A slow listing
    # should not end the comparison before the first decision is reviewed.
    assert {:ok, proposals} = Review.propose(m, timeout_ms: 5_000)

    for p <- proposals do
      assert p.keep["entry_id"] == source.id
      assert :ok = Review.approve(m, p)
    end

    length(proposals)
  end

  defp size(path), do: Enum.sum(for file <- Path.wildcard(path), do: File.stat!(file).size)
end
