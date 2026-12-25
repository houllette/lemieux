defmodule Lemieux.Extensions.SystemOne.InferenceTest do
  use ExUnit.Case, async: true
  alias Lemieux.Extensions.Planning
  alias Lemieux.Extensions.SystemOne.Inference
  alias Lemieux.{Harness, RequestSnapshot, Session}
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.{JSONL, Memory}
  alias Lemieux.Tools.Read
  alias LemieuxTest.SystemOne, as: Test
  alias LemieuxTest.SystemOne.Efforts

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    runtime = Module.concat(__MODULE__, "Instance#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    client = Test.client()
    on_exit(fn -> Test.close(client) end)

    File.write!(
      Path.join(dir, "build.log"),
      Enum.map_join(1..200, "\n", fn
        105 -> "failed: E77"
        n -> "progress: refreshed one more archive in batch #{n}"
      end)
    )

    %{runtime: runtime, client: client, dir: dir}
  end

  defp run(data, mode, steps, setup \\ []) do
    opts = [
      features: Keyword.get(setup, :features, [:effort, :evidence]),
      mode: mode,
      client: data.client,
      # A cold ReqLLM call under load can trip the interactive circuit breaker
      # before the stub replies. ClientTest exercises the deadline itself.
      timeout_ms: 10_000,
      input_per_million: 0.0,
      output_per_million: 0.0
    ]

    recipe = Keyword.get(setup, :before, []) ++ [{Inference, opts}]
    {:ok, harness} = Harness.assemble(Harness.new(tools: [Read]), recipe)
    scripted = Scripted.new(steps)
    provider = if setup[:unsupported], do: scripted, else: {Efforts, scripted}
    {:ok, store} = Memory.new()

    {:ok, session} =
      Lemieux.start_session(
        supervisor: data.runtime,
        provider: provider,
        model: "test:fixed",
        harness: harness,
        cwd: data.dir,
        store: store,
        params: Keyword.get(setup, :params, [])
      )

    if setup[:plan] do
      assert {:ok, _} =
               Planning.set(session, [
                 %{"title" => "private plan", "status" => "pending"}
               ])
    end

    assert {:ok, %{stop_reason: :stop}} =
             Session.await(session, "Diagnose the failure in build.log.", setup[:input] || [])

    {session, Scripted.requests(scripted)}
  end

  @simple %{"complex" => {:noul, 0.03}, "verbatim" => {:noul, 0.02}}
  @hard %{"complex" => {:noul, 0.91}, "verbatim" => {:noul, 0.02}}
  @safe %{"risk" => {:noul, 0.04}}
  @review %{"risk" => {:noul, 0.90}}
  @ranks Map.new(1..8, &{"block_#{&1}", {:noul, 0.02}})

  defp read_steps do
    [Scripted.tool_call("c1", "read", %{"path" => "build.log"}), Scripted.complete("E77")]
  end

  test "log_runs can accompany a tool tree without sending goals or logs for ranking", data do
    for mode <- [:always, :shadow] do
      {session, [_, second]} =
        run(data, mode, read_steps(), features: [:discovery, :log_runs])

      read = Enum.find(second.entries, &(&1.type == :tool_result))
      assert read.payload["output"] =~ "followed by its line number" == (mode == :always)

      assert {:ok, %{value: %{"views" => [row]}}} =
               Session.document(session, "systemone_inference.view")

      assert row["compressed_lines"] > 100 and row["omitted_lines"] == 0
    end

    assert Test.requests(data.client) == []

    assert {:error, _} =
             Inference.init(features: [:evidence, :log_runs], mode: :always, client: data.client)
  end

  test "always uses two decisions on each side of the read and one bounded rank", data do
    Test.stub_sequence(
      data.client,
      Enum.map([@simple, @safe, @hard, @review, @ranks], &{:answers, &1})
    )

    {session, [first, second]} = run(data, :always, read_steps())

    assert {:ok, %{value: %{"attempts" => 5, "stopped" => false}}} =
             Session.document(session, "systemone_inference")

    assert first.model == "test:fixed"
    assert second.model == first.model
    assert first.params[:reasoning_effort] == "low"
    assert second.params[:reasoning_effort] == "high"
    assert Session.info(session).reasoning_effort == "default"
    sent = Enum.find(second.entries, &(&1.type == :tool_result))
    assert sent.payload["output"] =~ "105\tfailed: E77"
    assert sent.payload["output"] =~ "followed by its line number"
    snapshot = Session.snapshot(session)
    original = Enum.find(snapshot.entries, &(&1.type == :tool_result))
    assert original.id == sent.id
    refute original.payload["output"] =~ "followed by its line number"
    assert original.payload["output"] =~ "archive in batch 70"

    assert {:ok, %{value: %{"views" => [report]}}} =
             Session.document(session, "systemone_inference.view")

    assert report["view_digest"] == RequestSnapshot.entry_digest(sent)
    assert report["source_digest"] == RequestSnapshot.entry_digest(original)
    assert length(Test.requests(data.client)) == 5
    Test.verify!(data.client)
  end

  test "batched asks once for the routing questions", data do
    Test.stub(data.client, Map.merge(@hard, @review))
    {_, [request]} = run(data, :batched, [Scripted.complete("done")])
    assert request.params[:reasoning_effort] == "high"
    assert length(Test.requests(data.client)) == 1
  end

  test "shadow keeps the send view and effort unchanged, recording the proposed view", data do
    Test.stub_sequence(
      data.client,
      Enum.map([@simple, @safe, @hard, @review, @ranks], &{:answers, &1})
    )

    {session, [first, second]} = run(data, :shadow, read_steps())
    refute first.params[:reasoning_effort]
    refute second.params[:reasoning_effort]

    refute Enum.find(second.entries, &(&1.type == :tool_result)).payload["output"] =~
             "followed by its line number"

    assert {:ok, %{value: %{"views" => [_], "applied" => false, "effort" => "high"}}} =
             Session.document(session, "systemone_inference.view")

    Test.verify!(data.client)
  end

  test "adaptive avoids unnecessary calls for explicit and unsupported effort", data do
    {_, [request]} =
      run(data, :adaptive, [Scripted.complete("done")], params: [reasoning_effort: "high"])

    assert request.params[:reasoning_effort] == "high"
    {_, [unsupported]} = run(data, :adaptive, [Scripted.complete("done")], unsupported: true)
    refute unsupported.params[:reasoning_effort]
    assert Test.requests(data.client) == []
  end

  test "a pending plan cannot displace the goal, buy another route or hide later reads", data do
    Test.stub(data.client, Map.merge(@hard, @review))

    {_, [_, second]} =
      run(data, :adaptive, read_steps(),
        before: [Lemieux.Extensions.Planning],
        plan: true,
        features: [:log_runs, :effort]
      )

    [call] = Test.requests(data.client)
    body = IO.iodata_to_binary(call.body)
    assert JSON.decode!(body)["state"]["goal"] == "Diagnose the failure in build.log."
    refute body =~ "private plan"

    assert Enum.any?(
             second.entries,
             &(&1.type == :tool_result and &1.payload["output"] =~ "encoded exactly")
           )
  end

  test "ineligible inputs and ineffective effort settings send no routing requests", data do
    for options <- [
          [params: [reasoning_effort: "high"]],
          [unsupported: true],
          [input: [literal: true]],
          [input: [authored_ranges: [[0, 7]]]]
        ] do
      for mode <- [:batched, :always] do
        run(data, mode, [Scripted.complete("done")], Keyword.put(options, :features, [:effort]))
      end
    end

    assert Test.requests(data.client) == []
  end

  test "a scorer outage leaves independent local encoding available", data do
    Test.stub_http_error(data.client, 503)
    {_, [_, second]} = run(data, :adaptive, read_steps(), features: [:log_runs, :effort])

    assert Enum.any?(
             second.entries,
             &(&1.type == :tool_result and &1.payload["output"] =~ "encoded exactly")
           )

    refute second.params[:reasoning_effort]
    assert length(Test.requests(data.client)) == 1
  end

  test "incomplete routing cannot change effort or suppress evidence", data do
    Test.stub_http_error(data.client, 503)
    {_, [first, second]} = run(data, :always, read_steps())
    refute first.params[:reasoning_effort]
    refute second.params[:reasoning_effort]

    refute Enum.find(second.entries, &(&1.type == :tool_result)).payload["output"] =~
             "followed by its line number"

    assert length(Test.requests(data.client)) == 1
  end

  test "requires explicit destinations and data flows", data do
    for opts <- [
          [mode: :auto, features: [:effort]],
          [mode: :deterministic, features: [:effort]],
          [client: data.client, mode: :always],
          [mode: :always, features: [:effort]],
          [mode: :adaptive, client: data.client, features: [:effort], timeout_ms: 0],
          [
            mode: :always,
            client: data.client,
            provider: %{type: :typesafe, name: "typesafe", api_key: "test-only"},
            features: [:evidence]
          ],
          [mode: :always, client: data.client, features: [:effort], max_cost_usd: 0.1],
          [mode: :always, client: data.client, features: [:unknown]],
          [mode: :always, client: data.client, features: [:effort], max_evaluations: -1]
        ] do
      assert {:error, _} = Inference.init(opts)
    end

    assert {:ok, _} = Inference.init(mode: :deterministic, features: [:evidence])
    assert {:ok, opts} = Inference.init(mode: :always, client: data.client, features: [:effort])
    assert opts[:timeout_ms] == 2_000
    refute inspect(Inference.describe(opts)) =~ "typesafe-test-key"
  end

  test "cancel during a ReqLLM request leaves a durable claim and a resume does not duplicate spend",
       data do
    parent = self()

    Test.stub_callback(data.client, fn _request ->
      send(parent, {:in_flight, self()})
      Process.sleep(:timer.minutes(1))
      {:answers, @simple}
    end)

    opts = [
      mode: :always,
      features: [:effort],
      client: data.client,
      timeout_ms: :timer.minutes(1)
    ]

    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Inference, opts}])
    scripted = Scripted.new([Scripted.complete("ordinary answer")])

    session_opts = [
      supervisor: data.runtime,
      provider: {Efforts, scripted},
      model: "test:fixed",
      harness: harness,
      cwd: data.dir,
      store: JSONL.new(data.dir)
    ]

    {:ok, session} = Lemieux.start_session(session_opts)
    id = Session.id(session)
    assert :ok = Session.prompt(session, "A cancelled question")
    assert_receive {:in_flight, owner}
    ref = Process.monitor(owner)
    assert :ok = Session.cancel(session)
    assert_receive {:DOWN, ^ref, :process, ^owner, _}

    assert {:ok, %{value: %{"pending" => digest}}} =
             Session.document(session, "systemone_inference")

    assert Session.budget(session).spent_usd == nil
    assert byte_size(digest) == 64
    assert [] == Scripted.requests(scripted)

    :ok =
      DynamicSupervisor.terminate_child(
        Lemieux.Supervisor.session_supervisor(data.runtime),
        session
      )

    {:ok, resumed} = Lemieux.resume_session(Keyword.put(session_opts, :resume, id))
    assert Session.budget(resumed).spent_usd == nil
    assert {:ok, %{text: "ordinary answer"}} = Session.await(resumed, "New question")

    assert {:ok, %{value: %{"pending" => ^digest}}} =
             Session.document(resumed, "systemone_inference")

    assert [request] = Scripted.requests(scripted)
    refute request.params[:reasoning_effort]
    assert length(Test.requests(data.client)) == 1
  end
end
