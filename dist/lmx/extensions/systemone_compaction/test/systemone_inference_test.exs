defmodule LemieuxSystemOneInferenceTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Harness, Provider, RequestSnapshot, Session}
  alias Lemieux.Providers.Scripted
  alias Lemieux.Tools.Read
  alias LemieuxSystemOneInference, as: Inference
  alias LemieuxSystemOne.Test

  @moduletag :tmp_dir

  defmodule Efforts do
    @behaviour Provider
    @impl true
    def run(provider, request, emit), do: Provider.run(provider, request, emit)
    @impl true
    def reasoning_efforts(_provider, _model), do: ["default", "low", "high"]
  end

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
      input_per_million: 0.0,
      output_per_million: 0.0
    ]

    {:ok, harness} = Harness.assemble(Harness.new(tools: [Read]), [{Inference, opts}])
    scripted = Scripted.new(steps)
    provider = if setup[:unsupported], do: scripted, else: {Efforts, scripted}

    {:ok, session} =
      Lemieux.start_session(
        supervisor: data.runtime,
        provider: provider,
        model: "test:fixed",
        harness: harness,
        cwd: data.dir,
        store: Lemieux.Store.JSONL.new(data.dir),
        params: Keyword.get(setup, :params, [])
      )

    assert {:ok, %{stop_reason: :stop}} =
             Session.await(session, "Diagnose the failure in build.log.")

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
    assert {:ok, %{value: %{"attempts" => 5}}} = Session.document(session, "systemone_inference")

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
          [],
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

    opts = [mode: :always, features: [:effort], client: data.client]
    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Inference, opts}])
    scripted = Scripted.new([Scripted.complete("ordinary answer")])

    session_opts = [
      supervisor: data.runtime,
      provider: {Efforts, scripted},
      model: "test:fixed",
      harness: harness,
      cwd: data.dir,
      store: Lemieux.Store.JSONL.new(data.dir)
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

    assert byte_size(digest) == 64
    assert [] == Scripted.requests(scripted)

    :ok =
      DynamicSupervisor.terminate_child(
        Lemieux.Supervisor.session_supervisor(data.runtime),
        session
      )

    {:ok, resumed} = Lemieux.resume_session(Keyword.put(session_opts, :resume, id))
    assert {:ok, %{text: "ordinary answer"}} = Session.await(resumed, "New question")

    assert {:ok, %{value: %{"pending" => ^digest}}} =
             Session.document(resumed, "systemone_inference")

    assert [request] = Scripted.requests(scripted)
    refute request.params[:reasoning_effort]
    assert length(Test.requests(data.client)) == 1
  end
end
