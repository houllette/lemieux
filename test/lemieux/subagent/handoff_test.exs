defmodule Lemieux.Subagent.HandoffTest do
  use ExUnit.Case, async: true

  alias Lemieux.Providers.Scripted
  alias Lemieux.Store
  alias Lemieux.Subagent
  alias Lemieux.Subagent.Definition
  alias Lemieux.Subagent.Delegate
  alias Lemieux.Subagent.Replay
  alias Lemieux.Subagent.Request
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Tool.FileState

  @moduletag :tmp_dir

  setup ctx do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Sup, name: runtime})
    store = Store.JSONL.new(Path.join(ctx.tmp_dir, "sessions"))
    opts = [supervisor: runtime, store: store, cwd: ctx.tmp_dir, subscriber: self()]
    %{runtime: runtime, store: store, opts: opts, admission: Sup.subagent_admission(runtime)}
  end

  defp parent(ctx) do
    {:ok, parent} =
      Lemieux.start_session(
        ctx.opts ++ [model: "test:parent", tools: [], provider: Scripted.new([])]
      )

    parent
  end

  defp launch(parent, provider, extra \\ []) do
    scout =
      Definition.new(
        id: "scout",
        model: "test:scout",
        tools: [Lemieux.Tools.Read],
        max_requests: 4,
        description: "Scout",
        system_prompt: "Investigate"
      )

    task =
      Subagent.Task.new(
        objective: "Review contract",
        snapshot: %{"revision" => "fixture"},
        acceptance_criteria: ["Each finding must have a source"]
      )

    Subagent.spawn_many(
      parent,
      [Request.new(scout, task)],
      [max_cost_usd: 1, providers: %{"scout" => provider}] ++ extra
    )
  end

  test "a provider cutoff retains text, fails the call and records why, even on replay", ctx do
    pid = parent(ctx)

    for reason <- [:length, :content_filter, :unknown] do
      provider = Scripted.new([Scripted.complete("The result is incom", finish_reason: reason)])
      {:ok, ref} = launch(pid, provider)
      assert {:ok, %{status: :failed, results: [child]} = result} = Subagent.await(ref, 5000)

      assert {child.status, child.format, child.answer} ==
               {:failed, :prose, "The result is incom"}

      assert Enum.any?(child.uncertainties, &String.contains?(&1, "incomplete"))
      assert child.stop_reason == Atom.to_string(reason)
      assert {:ok, ^child} = Replay.child_result(ctx.store, result.parent_id, child.child_id)
      assert {:error, encoded} = Delegate.outcome(result)
      assert {:ok, %{"status" => "failed", "error" => message}} = JSON.decode(encoded)
      assert message =~ "incomplete"
      assert {:error, limited} = Delegate.outcome(result, 240)
      assert byte_size(limited) <= 240
      assert {:ok, %{"status" => "failed"}} = JSON.decode(limited)
    end
  end

  test "unsupported high confidence is visible and acceptance is not self-certified", ctx do
    provider = Scripted.new([report("yes", [])])
    {:ok, ref} = launch(parent(ctx), provider)
    assert {:ok, %{status: :ok, results: [child]}} = Subagent.await(ref, 5000)
    assert child.format == :structured
    assert [%{"claim" => "yes", "confidence" => "high", "evidence" => []}] = child.findings
    assert %{"status" => "unsupported", "claims" => [%{"status" => "uncited"}]} = child.evidence
    assert %{"status" => "unverified"} = child.acceptance
  end

  defp report(claim, citations) do
    Scripted.complete(
      JSON.encode!(%{
        "answer" => claim,
        "findings" => [%{"claim" => claim, "confidence" => "high", "evidence" => citations}]
      })
    )
  end

  defp citation(locator), do: %{"ref" => "value.txt", "locator" => locator}

  defp read_turn do
    Scripted.tool_call("read1", "read", %{"path" => "./value.txt", "offset" => 2, "limit" => 2})
  end

  test "a citation is tied to the actual window and the host can verify separately", ctx do
    file = Path.join(ctx.tmp_dir, "value.txt")
    File.write!(file, "one\ntwo\nthree\nfour\n")
    digest = FileState.fingerprint(File.read!(file))
    provider = Scripted.new([read_turn(), report("two", [citation("L2-L3")])])

    check = fn child ->
      [%{"entry_id" => entry}] = child.evidence["reads"]
      {:pass, [entry]}
    end

    {:ok, ref} =
      launch(parent(ctx), provider,
        check_sources: true,
        acceptance_checks: %{"Each finding must have a source" => check}
      )

    assert {:ok, %{status: :ok, results: [child]} = result} = Subagent.await(ref, 5000)
    assert %{"status" => "observed", "reads" => [window], "claims" => [claim]} = child.evidence

    assert %{
             "path" => "value.txt",
             "first" => 2,
             "last" => 3,
             "sha256" => ^digest,
             "entry_id" => id
           } = window

    assert %{"status" => "observed", "sources" => [%{"entry_id" => ^id}]} = claim
    assert %{"status" => "passed"} = child.acceptance
    assert [%{"entry_id" => ^id, "status" => "current"}] = result.review["sources"]
    assert {:ok, entries} = Store.read(ctx.store, child.child_id)
    assert Enum.any?(entries, &(&1.id == id and &1.type == :tool_result))
    assert {:ok, ^result} = Replay.group_result(ctx.store, result.parent_id, ref.id)
  end

  test "missing reads, invented ranges, mismatched digests and errors stay unsupported", ctx do
    File.write!(Path.join(ctx.tmp_dir, "value.txt"), "one\ntwo\nthree\nfour\n")

    claims = [
      citation("L1"),
      citation("L2-L4"),
      citation("L3-L2"),
      citation("unknown"),
      Map.put(citation("L2"), "digest", "bogus"),
      %{"ref" => "missing", "locator" => "L1"}
    ]

    provider =
      Scripted.new([
        read_turn(),
        Scripted.tool_call("none", "read", %{"path" => "missing"}),
        report("maybe", claims)
      ])

    {:ok, ref} = launch(parent(ctx), provider, check_sources: true)
    assert {:ok, %{results: [child]} = group} = Subagent.await(ref, 5000)
    assert child.evidence["status"] == "unsupported"
    assert [claim] = child.evidence["claims"]

    assert Enum.map(claim["sources"], & &1["status"]) ==
             ~w(out_of_range out_of_range invalid_locator invalid_locator digest_mismatch unread)

    assert group.review["sources"] == []
  end

  test "changing an uncommitted file after the read is visible before integration", ctx do
    file = Path.join(ctx.tmp_dir, "value.txt")
    File.write!(file, "one\nFIRST\n")

    provider =
      Scripted.new([
        read_turn(),
        fn _request ->
          File.write!(file, "one\nSECOND\n")
          report("FIRST", [citation("2")])
        end
      ])

    {:ok, ref} = launch(parent(ctx), provider, check_sources: true)
    assert {:ok, %{status: :ok, results: [child]} = group} = Subagent.await(ref, 5000)
    assert child.evidence["status"] == "observed"
    assert [%{"status" => "stale"}] = group.review["sources"]
    assert child.acceptance["status"] == "unverified"
    refute JSON.encode!(group.review) =~ "SECOND"
  end

  test "the parent sees overlap and differing claims about the same lines", ctx do
    File.write!(Path.join(ctx.tmp_dir, "value.txt"), "one\ntwo\nthree\n")

    requests =
      for name <- ~w(first second) do
        definition =
          Definition.new(
            id: name,
            model: "test:scout",
            tools: [Lemieux.Tools.Read],
            max_requests: 2,
            description: "Reader",
            system_prompt: "Check the file"
          )

        Request.new(
          definition,
          Subagent.Task.new(objective: "Check #{name}", snapshot: %{"revision" => "fixture"})
        )
      end

    providers =
      for name <- ~w(first second), into: %{} do
        {name, Scripted.new([read_turn(), report(name, [citation("L2")])])}
      end

    {:ok, ref} = Subagent.spawn_many(parent(ctx), requests, max_cost_usd: 1, providers: providers)
    assert {:ok, %{results: [a, b], review: review}} = Subagent.await(ref, 5000)

    assert [%{"path" => "value.txt", "first" => 2, "last" => 3, "children" => ids}] =
             review["overlap"]

    assert ids == [a.child_id, b.child_id]
    assert [%{"path" => "value.txt", "first" => 2, "last" => 2}] = review["compare"]
    assert Enum.all?(review["sources"], &(&1["status"] == "unverified"))
  end
end
