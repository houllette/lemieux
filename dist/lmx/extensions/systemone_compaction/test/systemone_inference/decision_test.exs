defmodule LemieuxSystemOneInference.DecisionTest do
  use ExUnit.Case, async: true

  alias Lemieux.Session
  alias LemieuxSystemOneInference.Decision
  alias LemieuxSystemOne.Test

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Lemieux.Providers.Scripted.new([]),
        model: "test:model",
        store: Lemieux.Store.JSONL.new(dir)
      )

    client = Test.client()
    on_exit(fn -> Test.close(client) end)
    opts = [client: client, mode: :always, input_per_million: 1.0, output_per_million: 0.0]
    %{client: client, session: session, opts: opts, ctx: %{session: session}}
  end

  defp ask(ctx, opts, id \\ "turn") do
    Decision.ask(ctx, opts, "intent", id, %{"goal" => "private text"}, %{
      "hard" => "Requires reasoning?"
    })
  end

  test "reuses a decision on retries, debits once and keeps task data out of checkpoints",
       %{client: client, opts: opts, ctx: ctx, session: session} do
    Test.stub(client, %{"hard" => {:noul, 0.92}}, usage: %{input_tokens: 120, output_tokens: 1})
    assert {:ok, %{"hard" => 0.92}} = ask(ctx, opts)
    retry = Map.put(ctx, :retry, "new attempt")
    assert {:ok, %{"hard" => 0.92}} = ask(retry, opts)
    assert :skip = ask(retry, opts, "other")
    assert :skip = ask(ctx, Keyword.put(opts, :max_evaluations, 1), "other")
    assert {:ok, %{value: ledger}} = Session.document(session, "systemone_inference")
    assert ledger["attempts"] == 1
    refute JSON.encode!(ledger) =~ "private text"
    assert [%{"stage" => "intent", "status" => "ok"}] = ledger["decisions"]
    assert_in_delta Session.budget(session).spent_usd, 0.00012, 1.0e-9
    assert length(Test.requests(client)) == 1
  end

  test "closed choices keep only the label and charge even an unrecognized result",
       %{client: client, opts: opts, ctx: ctx, session: session} do
    pick = fn instruction ->
      Decision.pick(
        ctx,
        opts,
        "type",
        "turn",
        %{"goal" => "private"},
        {instruction, %{"a" => "private description", "b" => "alternate"}}
      )
    end

    reply = fn label ->
      %{
        "model" => "jev-latest",
        "usage" => %{"input_tokens" => 90, "output_tokens" => 2},
        "answers" => %{"pick" => %{"type" => "choice", "choice" => label}}
      }
    end

    Test.stub_response(client, reply.("a"))
    Test.stub_response(client, reply.("private guess"))
    assert {:ok, "a"} = pick.("First applicable")
    assert {:ok, "a"} = pick.("First applicable")
    assert :skip = pick.("Last applicable")
    assert :skip = pick.("Another criterion")
    assert length(Test.requests(client)) == 2
    assert_in_delta Session.budget(session).spent_usd, 0.00018, 1.0e-9
    assert {:ok, %{value: ledger}} = Session.document(session, "systemone_inference")
    assert ledger["attempts"] == 2
    refute JSON.encode!(ledger) =~ "private"
  end

  test "aging a score out of the visible history never buys it again",
       %{client: client, opts: opts, ctx: ctx, session: session} do
    for n <- 1..18 do
      Test.stub(client, %{"hard" => {:noul, 0.92}})
      assert {:ok, _} = ask(ctx, opts, n)
    end

    assert :skip = ask(ctx, opts, 1)
    assert {:ok, %{"hard" => 0.92}} = ask(ctx, opts, 18)
    assert {:ok, %{value: ledger}} = Session.document(session, "systemone_inference")
    assert length(ledger["decisions"]) == 16
    assert ledger["attempts"] == 18
    assert length(Test.requests(client)) == 18
  end

  test "an unpriced cap, exhausted reservation and incomplete prior attempt all fail closed",
       %{client: client, opts: opts, ctx: ctx, session: session} do
    capped = Keyword.merge(opts, max_cost_usd: 0.0002, reservation_per_call_usd: 0.0002)
    assert :skip = ask(ctx, Keyword.delete(capped, :input_per_million))
    Test.stub(client, %{"hard" => {:noul, 0.92}}, usage: %{input_tokens: 120, output_tokens: 1})
    assert {:ok, _} = ask(ctx, capped)
    assert :skip = ask(ctx, capped, "next")
    {:ok, doc} = Session.document(session, "systemone_inference")

    {:ok, _} =
      Session.put_document(
        session,
        "systemone_inference",
        doc.revision,
        Map.put(doc.value, "pending", "interrupted")
      )

    assert :skip = ask(ctx, opts, "next")
    assert length(Test.requests(client)) == 1
  end

  test "a missing score cannot steer the request and subsequent attempts stop on failure",
       %{client: client, opts: opts, ctx: ctx, session: session} do
    Test.stub(client, %{"other" => {:noul, 1.0}})
    assert :skip = ask(ctx, opts)
    assert :skip = ask(ctx, opts, "next")

    assert {:ok, %{value: %{"decisions" => [%{"status" => "failed"}]}}} =
             Session.document(session, "systemone_inference")

    assert length(Test.requests(client)) == 1
  end

  test "the shared job keeps its last generation slot and sidecar usage settles once",
       %{client: client, opts: opts, ctx: ctx, session: session} do
    budget = start_supervised!({Lemieux.JobBudget, max_requests: 2})
    ctx = Map.put(ctx, :job_budget, budget)
    Test.stub(client, %{"hard" => {:noul, 0.92}}, usage: %{input_tokens: 100, output_tokens: 2})
    assert {:ok, _} = ask(ctx, opts, "first")
    assert :skip = ask(ctx, opts, "second")
    assert %{requests: 1, active: 0, spent_usd: spent} = Lemieux.JobBudget.snapshot(budget)
    assert_in_delta spent, 0.0001, 0.000001

    assert {:ok, %{value: %{"attempts" => 1} = value}} =
             Session.document(session, "systemone_inference")

    refute value["pending"]
    assert length(Test.requests(client)) == 1
  end

  test "a denied job reservation or mismatched model cannot select a branch",
       %{client: client, opts: opts, ctx: ctx} do
    budget = start_supervised!({Lemieux.JobBudget, max_cost_usd: 0.0001})

    assert :skip =
             ask(
               Map.put(ctx, :job_budget, budget),
               Keyword.put(opts, :reservation_per_call_usd, 0.001)
             )

    assert Test.requests(client) == []
    Test.stub(client, %{"hard" => {:noul, 0.99}}, model: "unexpected")
    assert :skip = ask(ctx, opts)
    assert :skip = ask(ctx, opts, "next")
    assert length(Test.requests(client)) == 1
  end

  test "a malformed checkpoint cannot start work or supply a cached score",
       %{client: client, opts: opts, ctx: ctx, session: session} do
    {:ok, _} =
      Session.put_document(session, "systemone_inference", 0, %{
        "attempts" => -1,
        "decisions" => []
      })

    Test.stub(client, %{"hard" => {:noul, 0.92}})
    assert :skip = ask(ctx, opts)
    assert Test.requests(client) == []
  end
end
