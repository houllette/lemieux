Code.require_file("../../../examples/agents/standing/retrieval.exs", __DIR__)

defmodule Lemieux.Memory.RetrievalTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Entry, Harness, Memory, Store}
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.MemoryBackend
  alias Standing.Retrieval

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    report? = System.get_env("MEMORY_REPORT") == "1"
    {storage, store} = stores(dir, report?)
    opts = Keyword.put(storage, :scope, {:project, "one"})
    {:ok, m} = Memory.new(opts)
    first = save(m, "print.format", "Press exports use amber")
    save(m, "print.format", "Press exports use quartz", first["entry_id"])
    save(m, "test.command", "Run checks with verify")
    save(m, "queue.delay", "Retry backoff uses jitter")
    save(m, "private", "Press exports use forbidden")
    {:ok, other} = Memory.new(Keyword.put(opts, :scope, {:project, "two"}))
    save(other, "print.format", "Press exports use remote")

    {:ok, reader} =
      Memory.new(
        opts ++
          [
            access: :read_only,
            authorize: fn
              :recall, "private", _ -> :deny
              _, _, _ -> :allow
            end
          ]
      )

    %{m: m, reader: reader, store: store, report?: report?}
  end

  # The published comparison measures the file-backed stores. For the
  # policy checks, a correction must land inside the sample's 500 ms
  # lookup even when the file server is busy with other tests.
  defp stores(dir, true), do: {[directory: dir], Store.JSONL.new(Path.join(dir, "sessions"))}

  defp stores(_dir, false) do
    {:ok, store} = Store.Memory.new()
    {[backend: MemoryBackend.start!()], store}
  end

  test "compare a frozen question set with the same one-request answer policy", c do
    for strategy <- [:exact, :lexical, {:embedding, "concepts-v1", &Retrieval.concepts/1}] do
      observations =
        for {question, expected} <- Retrieval.questions() do
          {result, [request]} = run(c, strategy, question, [&answer/1])
          r = receipt(result)
          assert r["outcome"] in ["selected", "unqualified"], inspect({question, r})
          refute inspect(request.entries) =~ ~r/forbidden|remote|amber/
          actual = if result.text == "unknown", do: nil, else: result.text

          {actual == expected, actual != nil and actual != expected, r["latency_us"],
           r["added_bytes"]}
        end

      correct = Enum.count(observations, &elem(&1, 0))
      false_hits = Enum.count(observations, &elem(&1, 1))
      method = if is_atom(strategy), do: strategy, else: :embedding

      if c.report? do
        IO.puts(
          JSON.encode!(%{
            method: method,
            correct: correct,
            false_hits: false_hits,
            latency_us: Enum.sum(Enum.map(observations, &elem(&1, 2))),
            added_bytes: Enum.sum(Enum.map(observations, &elem(&1, 3)))
          })
        )
      end

      assert {correct, false_hits} ==
               %{exact: {9, 0}, lexical: {9, 3}, embedding: {15, 3}}[method]
    end
  end

  test "ranking sees only authorized current records, and a correction during ranking withholds the result",
       c do
    parent = self()

    embed = fn texts ->
      {:ok, [row]} = Memory.recall(c.m, ["print.format"])
      replacement = save(c.m, "print.format", "New decision", row["entry_id"])
      send(parent, {:corrected, texts, replacement["entry_id"]})
      Retrieval.concepts(texts)
    end

    {result, [_]} = run(c, {:embedding, "v1", embed}, "publish proofs", [&answer/1])
    assert_received {:corrected, texts, id}
    assert {:ok, [%{"entry_id" => ^id}]} = Memory.recall(c.reader, ["print.format"])
    refute inspect(texts) =~ ~r/forbidden|remote|amber/
    assert result.text == "unknown"
    assert %{"outcome" => "stale", "added_bytes" => 0} = receipt(result)
  end

  test "abstain on ambiguity, provider failure, interrupted indexing or deletion", c do
    for {strategy, question, outcome} <- [
          {:lexical, "press checks", "unqualified"},
          {{:embedding, "v1", fn _ -> {:error, :offline} end}, "press", "unavailable"},
          {{:embedding, "v1", fn _ -> exit(:interrupted) end}, "press", "source_failed"}
        ] do
      {result, [_]} = run(c, strategy, question, [&answer/1])
      assert receipt(result)["outcome"] == outcome
      assert result.text == "unknown"
    end

    {:ok, [row]} = Memory.recall(c.m, ["print.format"])
    :ok = Memory.forget(c.m, "print.format", row["entry_id"])

    {result, [_]} =
      run(c, {:embedding, "v1", &Retrieval.concepts/1}, "publish proofs", [&answer/1])

    assert receipt(result)["outcome"] == "unqualified"
    assert result.text == "unknown"
  end

  @tag capture_log: true
  test "retry revalidates the same selection without another embedding", c do
    parent = self()

    embed = fn texts ->
      send(parent, :batch)
      Retrieval.concepts(texts)
    end

    {result, [_, _]} =
      run(c, {:embedding, "v1", embed}, "publish proofs", [Scripted.stream_timeout(), &answer/1])

    assert_received :batch
    refute_received :batch
    assert result.text == "quartz"
    assert receipt(result)["outcome"] == "reused"
  end

  @tag capture_log: true
  test "a withdrawal between attempts withholds the previous evidence", c do
    drop = fn _ ->
      {:ok, [row]} = Memory.recall(c.m, ["print.format"])
      :ok = Memory.forget(c.m, "print.format", row["entry_id"])
      Scripted.stream_timeout()
    end

    {result, [_, retry]} =
      run(c, {:embedding, "v1", &Retrieval.concepts/1}, "publish proofs", [drop, &answer/1])

    assert result.text == "unknown"
    assert receipt(result)["outcome"] == "not_found"
    refute inspect(retry.entries) =~ "quartz"
  end

  defp save(m, key, text, prior \\ nil) do
    source = Entry.new(:user, %{"text" => text})

    {:ok, row} =
      Memory.record(m, {"writer", source}, %{key: key, excerpt: text, previous_entry_id: prior})

    row
  end

  defp answer(request) do
    text =
      for e <- request.entries,
          e.payload["source"] == "source_memory",
          into: "",
          do: e.payload["text"]

    Scripted.complete(Enum.find(~w(quartz verify jitter), "unknown", &String.contains?(text, &1)))
  end

  defp receipt(result) do
    r =
      Enum.find(
        Enum.reverse(result.entries),
        &(&1.type == :extension_state and &1.payload["namespace"] == "retrieval")
      )

    r.payload["value"]
  end

  defp run(c, strategy, question, script) do
    provider = Scripted.new(script)

    {:ok, harness} =
      Harness.assemble(Harness.new(), [{SourceMemory, Retrieval.policy(c.reader, strategy)}])

    {:ok, result} =
      Lemieux.run(question,
        supervisor: __MODULE__,
        store: c.store,
        model: "test:scripted",
        provider: provider,
        tools: [],
        harness: harness,
        provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
      )

    assert result.stop_reason == :stop
    {result, Scripted.requests(provider)}
  end
end
