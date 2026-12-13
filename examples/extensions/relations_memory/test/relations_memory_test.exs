defmodule RelationsMemoryTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Entry, Harness, Request, Session, Store, Transcript}
  alias Lemieux.Providers.Scripted
  alias Relations.{Decision, Evidence, Passage, Recall}
  alias RelationsMemory.Capture

  @moduletag :tmp_dir
  @first "Exponential backoff uses profile amber."
  @correction "The approved queue setting is profile quartz."
  @unrelated "The garden lattice uses cedar."
  @task "Configure exponential backoff"

  setup %{tmp_dir: dir} do
    sup = :"relations_memory_test_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: sup})
    graph = start_supervised!(Relatex)
    :ok = Recall.install(graph)
    store = Store.JSONL.new(Path.join(dir, "sessions"))

    opts = [
      store: store,
      receipts: Store.JSONL.new(Path.join(dir, "receipts")),
      authorize: fn _ -> {:ok, "project", "grant-1", graph} end,
      capture: &capture/2
    ]

    %{store: store, supervisor: sup, opts: opts, graph: graph}
  end

  test "incidental English words cannot select unrelated evidence", c do
    seed(c)

    for question <- ["The best cake", "Which fruit is best?", "the and a"] do
      {_result, [request]} = run(c, question, [Scripted.complete("done")])
      assert context_text(request) == ""
    end
  end

  test "vector-only paraphrase finds the correction; wrong embedding space and failed encoder abstain",
       c do
    parent = self()

    encoder =
      Lemieux.Embeddings.new("fixture-v1", fn kind, [text] ->
        send(parent, {kind, text})
        vector = if text in [@first, "pace attempts"], do: [1.0, 0.0], else: [0.0, 1.0]
        {:ok, [vector]}
      end)

    assert :ok = RelationsMemory.install(c.graph, encoder, 2)
    assert {:error, _} = RelationsMemory.init(Keyword.put(c.opts, :embedder, encoder))

    query = fn
      %{type: :user, payload: %{"text" => text}} -> text
      _ -> nil
    end

    c = %{
      c
      | opts: Keyword.merge(c.opts, embedder: encoder, query: query, min_vector_score: 0.99)
    }

    seed(c)
    assert_receive {:document, @first}
    assert_receive {:document, @correction}
    {result, [request]} = run(c, "pace attempts", [Scripted.complete("done")])
    assert_receive {:query, "pace attempts"}
    assert context_text(request) =~ "quartz"
    refute context_text(request) =~ "amber"
    assert receipt(c, result)["embedder"] == "fixture-v1"
    assert {:ok, []} == Recall.search(c.graph, "pace attempts")
    other = %{encoder | id: "fixture-v2"}
    assert {:error, :model_mismatch} = RelationsMemory.install(c.graph, other, 2)

    for bad <- [other, %{encoder | encode: fn _, _ -> {:error, :unavailable} end}] do
      failed = %{c | opts: Keyword.put(c.opts, :embedder, bad)}
      {result, [request]} = run(failed, @task, [Scripted.complete("done")])
      assert context_text(request) == ""
      assert receipt(failed, result)["outcome"] == "unavailable"
    end
  end

  test "a failed embedding or missing encoder cannot advance a capture cursor or leave a lexical row",
       c do
    encoder = Lemieux.Embeddings.new("offline", fn _, _ -> {:error, :offline} end)
    assert :ok = RelationsMemory.install(c.graph, encoder, 2)
    {result, _} = run(c, @first, [Scripted.complete("ok")], harness: Harness.new())
    parent = self()

    ack = fn seq ->
      send(parent, {:ack, seq})
      :ok
    end

    for unavailable <- [encoder, nil] do
      assert {:error, _} =
               Capture.catch_up(
                 c.store,
                 result.session_id,
                 c.graph,
                 -1,
                 &capture/2,
                 ack,
                 unavailable
               )

      assert {:ok, []} = Recall.search(c.graph, "exponential")
    end

    refute_receive {:ack, _}, 30
    fixed = %{encoder | encode: fn _, _ -> {:ok, [[1.0, 0.0]]} end}

    assert {:ok, _} =
             Capture.catch_up(c.store, result.session_id, c.graph, -1, &capture/2, ack, fixed)

    assert_receive {:ack, _}
    assert {:ok, [_]} = Recall.search(c.graph, "exponential")
  end

  test "a fresh tool-free request acts on the correction with a citation; unrelated and disabled controls select nothing",
       c do
    seed(c)

    model = fn request ->
      Scripted.complete(
        if context_text(request) =~ "quartz", do: "profile=quartz", else: "profile=unset"
      )
    end

    {enabled_us, {enabled, [request]}} = :timer.tc(fn -> run(c, @task, [model]) end)

    {baseline_us, {baseline, [plain]}} =
      :timer.tc(fn -> run(c, @task, [model], harness: Harness.new()) end)

    {control, [unrelated]} = run(c, "Summarize penguins", [model])
    assert enabled.text == "profile=quartz"
    assert baseline.text == "profile=unset"
    assert control.text == baseline.text
    assert request.tools == [] && plain.tools == []
    assert plain.system == unrelated.system
    assert receipt(c, control)["outcome"] == "no_match"
    assert receipt(c, control)["token_upper_bound"] == 0
    assert receipt(c, enabled)["latency_us"] <= enabled_us

    if System.get_env("RELATIONS_MEMORY_REPORT") == "1" do
      IO.puts(
        JSON.encode!(%{
          recall_enabled: %{
            task: enabled.text,
            elapsed_us: enabled_us,
            estimated_added_tokens: receipt(c, enabled)["token_upper_bound"],
            lookup_us: receipt(c, enabled)["latency_us"]
          },
          recall_disabled: %{
            task: baseline.text,
            elapsed_us: baseline_us,
            estimated_added_tokens: 0
          },
          unrelated: %{
            task: control.text,
            estimated_added_tokens: receipt(c, control)["token_upper_bound"]
          }
        })
      )
    end

    assert receipt(c, enabled)["added_bytes"] ==
             Request.input_bytes(request) - Request.input_bytes(plain)

    assert [%{"decision" => "queue-v2", "citations" => [citation]}] =
             receipt(c, enabled)["selected"]

    assert citation["excerpt"] == @correction
    assert [session, revision, entry_id] = citation["source"]
    assert {:ok, entries} = Store.read(c.store, session)
    entry = Enum.find(entries, &(&1.id == entry_id))
    assert entry.payload["text"] == @correction
    assert revision == Base.encode16(:crypto.hash(:sha256, Entry.encode!(entry)), case: :lower)
    assert context_text(request) =~ entry_id
    refute context_text(request) =~ "amber"
    refute context_text(request) =~ "cedar"
    assert [%{payload: snapshot}] = Enum.filter(enabled.entries, &(&1.type == :request))
    assert snapshot["system"] == request.system && request.system == plain.system
    assert receipt(c, enabled)["context_entry_id"] in snapshot["entry_ids"]
    assert receipt(c, enabled)["context_text"] == context_text(request)
  end

  @tag capture_log: true
  test "a provider retry reuses the selected evidence after a new graph revision; revocation withholds it",
       c do
    seed(c)
    {:ok, grants} = Agent.start_link(fn -> "grant-1" end)

    opts =
      Keyword.put(c.opts, :authorize, fn _ ->
        {:ok, "project", Agent.get(grants, & &1), c.graph}
      end)

    for mutation <- [:correct, :revoke] do
      change = fn _ ->
        case mutation do
          :correct ->
            ref = {"release-review", "v3", "body"}
            {:ok, _} = Passage.put(c.graph, ref, {:text, "Use profile bronze."})

            {:ok, _} =
              Decision.record(c.graph, %Decision{
                id: "queue-v3",
                subject: "queue",
                text: "Use bronze.",
                sources: [ref],
                supersedes: "queue-v2"
              })

          :revoke ->
            Agent.update(grants, fn _ -> "grant-2" end)
        end

        Scripted.stream_timeout()
      end

      {result, [original, retry]} =
        run(c, @task, [change, Scripted.complete("ok")],
          harness: harness(opts),
          provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
        )

      [first, second] = receipts(c, result)
      assert first["outcome"] == "selected"
      assert second["after_request_id"]

      if mutation == :correct do
        assert context_text(original) == context_text(retry)
        assert second["outcome"] == "reused"

        [original_snapshot, retried_snapshot] =
          Enum.filter(result.entries, &(&1.type == :request))

        assert RelationsMemory.Receipts.delivered?(first, original_snapshot.payload)
        refute RelationsMemory.Receipts.delivered?(first, retried_snapshot.payload)
        assert first["selected"] == second["selected"]
        assert context_text(retry) =~ "quartz"
        refute context_text(retry) =~ "bronze"
      else
        assert context_text(original) =~ "bronze"
        refute context_text(retry) =~ "bronze"
        refute Enum.any?(retry.entries, &(Entry.encode!(&1) =~ "bronze"))
        assert second["outcome"] == "retry_withheld"
        assert second["selected"] == []
      end
    end
  end

  test "crash after a graph write, redelivery, fork and resume give the tool observation one source",
       c do
    File.write!(Path.join(c.tmp_dir, "profile.txt"), "queue uses teal; secret")

    {source, _} =
      run(
        c,
        "Read profile.txt",
        [
          Scripted.tool_call("call-1", "read", %{"path" => "profile.txt"}),
          Scripted.complete("Read it.")
        ],
        cwd: c.tmp_dir,
        tools: [Lemieux.Tools.Read],
        harness: Harness.new()
      )

    session = source.session_id
    tool = Enum.find(source.entries, &(&1.type == :tool_result))

    parent = self()

    worker =
      spawn(fn ->
        result = Capture.catch_up(c.store, session, c.graph, -1, &capture/2)
        send(parent, {:before_ack, result})
        Process.sleep(:infinity)
      end)

    monitor = Process.monitor(worker)
    assert_receive {:before_ack, {:ok, cursor}}
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}

    assert {:ok, ^cursor} = Capture.catch_up(c.store, session, c.graph, -1, &capture/2)
    assert {:ok, fork} = Transcript.fork(c.store, session)
    {result, [_]} = run(c, "teal", [Scripted.complete("ok")], resume: fork)
    assert receipt(c, result)["outcome"] == "selected"
    assert {:ok, []} = Evidence.recall(c.graph, fork)

    assert {:ok, [%{output: redacted, metadata: %{"entry_id" => entry_id}}]} =
             Evidence.recall(c.graph, session)

    assert redacted =~ "queue uses teal"
    refute redacted =~ "secret"
    assert entry_id == tool.id
    assert {:ok, [hit]} = Recall.search(c.graph, "teal")
    assert [passage] = hit.citations
    assert passage.evidence == {session, "call-1"}
    refute passage.text =~ "secret"
    assert {:ok, ["tool-queue"]} = Decision.dependents(c.graph, passage.ref)
  end

  @tag capture_log: true
  test "a subsequent hook can redact, drop or deny a prepared selection before dispatch", c do
    seed(c)

    for action <- [:redact, :drop] do
      rewrite = fn request, _ ->
        entries =
          Enum.flat_map(request.entries, fn entry ->
            if entry.payload["source"] == "relations.memory" do
              case action do
                :redact -> [%{entry | payload: Map.put(entry.payload, "text", "redacted")}]
                :drop -> []
              end
            else
              [entry]
            end
          end)

        {:ok, %{request | entries: entries}}
      end

      h = Harness.append_hooks(harness(c.opts), prepare_next_turn: rewrite)

      {result, [original, retry]} =
        run(c, @task, [Scripted.stream_timeout(), Scripted.complete("ok")],
          harness: h,
          provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
        )

      [prep, retried] = receipts(c, result)
      [snapshot, _] = Enum.filter(result.entries, &(&1.type == :request))
      assert prep["context_text"] =~ "quartz"
      refute RelationsMemory.Receipts.delivered?(prep, snapshot.payload)
      assert retried["outcome"] == "retry_withheld"

      for request <- [original, retry],
          entry <- request.entries,
          do: refute(Entry.encode!(entry) =~ "quartz")
    end

    provider = Scripted.new([])
    h = Harness.append_hooks(harness(c.opts), prepare_next_turn: fn _, _ -> {:deny, :policy} end)
    {:ok, denied} = Lemieux.run(@task, normal_opts(c, provider, harness: h))
    assert denied.stop_reason == :hook_failed
    assert receipt(c, denied)["context_text"] =~ "quartz"
    assert Scripted.requests(provider) == []
    refute Enum.any?(denied.entries, &(&1.type == :request))
  end

  test "a timed-out backlog resumes from the last committed capture", c do
    {first, _} = run(c, @first, [Scripted.complete("ok")], harness: Harness.new())

    run(c, @correction, [Scripted.complete("ok")],
      resume: first.session_id,
      harness: Harness.new()
    )

    {:ok, visits} = Agent.start_link(fn -> %{} end)

    capture = fn session, entry ->
      times =
        Agent.get_and_update(visits, fn map ->
          count = Map.get(map, entry.id, 0) + 1
          {count, Map.put(map, entry.id, count)}
        end)

      if entry.payload["text"] == @correction && times == 1, do: Process.sleep(:infinity)
      capture(session, entry)
    end

    opts = [
      harness: harness(Keyword.merge(c.opts, capture: capture, timeout_ms: 500)),
      resume: first.session_id
    ]

    {interrupted, [request]} = run(c, @task, [Scripted.complete("ok")], opts)
    assert receipt(c, interrupted)["outcome"] == "timeout"
    assert context_text(request) == ""
    {recovered, [request]} = run(c, @task, [Scripted.complete("ok")], opts)
    assert receipt(c, recovered)["outcome"] == "selected"
    assert context_text(request) =~ "quartz"
    original_user = Enum.find(first.entries, &(&1.type == :user))
    assert Agent.get(visits, & &1[original_user.id]) == 1
  end

  test "capacity, graph failure and exhausted token budgets have visible, empty outcomes", c do
    seed(c)

    for {opts, expected} <- [
          {[authorize: fn _ -> {:error, :capacity} end], "capacity"},
          {[authorize: fn _ -> {:error, :disabled} end], "unavailable"},
          {[token_budget: 1], "no_eligible_hit_within_budget"},
          {[authorize: fn _ -> Process.sleep(:infinity) end, timeout_ms: 40], "timeout"}
        ] do
      {result, [request]} =
        run(c, @task, [Scripted.complete("ok")], harness: harness(Keyword.merge(c.opts, opts)))

      assert receipt(c, result)["outcome"] == expected
      assert receipt(c, result)["added_bytes"] == 0
      refute context_text(request) =~ "quartz"
    end
  end

  test "a project grant searches only its store and an occupied slot reports capacity", c do
    name = :"relations_memory_stores_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Relations.Stores, name: name, root: Path.join(c.tmp_dir, "graphs"), max_open: 1}
    )

    {:ok, graph} = Relations.Stores.open(name, "team-a")
    :ok = Recall.install(graph)
    seed(%{c | opts: Keyword.put(c.opts, :authorize, fn _ -> {:ok, "team-a", "v1", graph} end)})

    authorize_b = fn _ ->
      with {:ok, graph_b} <- Relations.Stores.open(name, "team-b"),
           :ok <- Recall.install(graph_b),
           do: {:ok, "team-b", "v1", graph_b}
    end

    opts = [harness: harness(Keyword.put(c.opts, :authorize, authorize_b))]
    {full, [_]} = run(c, @task, [Scripted.complete("ok")], opts)
    assert receipt(c, full)["outcome"] == "capacity"
    :ok = Relations.Stores.close(name, "team-a")
    {isolated, [request]} = run(c, @task, [Scripted.complete("ok")], opts)
    assert receipt(c, isolated)["outcome"] == "no_match"
    refute context_text(request) =~ "quartz"
  end

  test "a host route picks one cold store within the project or abstains", c do
    manager = :"routes_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Relations.Stores, name: manager, root: Path.join(c.tmp_dir, "graphs"), max_open: 1}
    )

    routes = [
      {"other", "foreign", ~w(exponential backoff)},
      {"ops", "historical", ~w(exponential backoff archive)},
      {"ops", "current", ~w(exponential backoff)}
    ]

    for {_, id, _} <- routes do
      {:ok, db} = Relations.Stores.open(manager, id)
      :ok = Recall.install(db)
      opts = Keyword.put(c.opts, :authorize, fn _ -> {:ok, id, "v1", db} end)

      if id == "current" do
        seed(%{c | opts: opts})
      else
        run(%{c | opts: opts}, @first, [Scripted.complete("old")])
      end

      :ok = Relations.Stores.close(manager, id)
    end

    parent = self()

    authorize = fn ctx ->
      {us, response} =
        :timer.tc(fn ->
          RelationsMemory.Route.open(manager, routes, {"ops", "epoch"}, ctx.recall_trigger)
        end)

      send(parent, {:route_us, us})
      response
    end

    opts = [
      harness: harness(Keyword.merge(c.opts, authorize: authorize, capture: fn _, _ -> :skip end))
    ]

    model = fn req ->
      Scripted.complete(if context_text(req) =~ "quartz", do: "quartz", else: "unset")
    end

    {elapsed, {result, [request]}} = :timer.tc(fn -> run(c, @task, [model], opts) end)
    assert result.text == "quartz"
    assert request.tools == []
    refute context_text(request) =~ "amber"
    r = receipt(c, result)
    assert_receive {:route_us, route_us}
    assert r["scope"] == "current"
    assert [%{"citations" => [%{"source" => [origin, rev, id]}]}] = r["selected"]
    {:ok, entries} = Store.read(c.store, origin)
    entry = Enum.find(entries, &(&1.id == id))
    assert entry.payload["text"] == @correction
    assert rev == Lemieux.Contract.sha256(Entry.encode!(entry))
    :ok = Relations.Stores.close(manager, "current")
    {unrelated, [_]} = run(c, "Summarize penguins", [model], opts)
    assert receipt(c, unrelated)["outcome"] == "no_match"
    {ambiguous, [_]} = run(c, "Exponential backoff archive", [model], opts)
    assert receipt(c, ambiguous)["outcome"] == "no_match"
    {:ok, _} = Relations.Stores.open(manager, "historical")
    {busy, [_]} = run(c, @task, [model], opts)
    assert busy.text == "unset"
    assert receipt(c, busy)["outcome"] == "capacity"

    if System.get_env("RELATIONS_MEMORY_REPORT") == "1" do
      IO.puts(
        JSON.encode!(%{
          cold_total_us: elapsed,
          route_us: route_us,
          prepare_us: r["latency_us"],
          added_bytes: r["added_bytes"]
        })
      )
    end
  end

  test "a derived latest message cannot trigger recall for the previous task", c do
    seed(c)

    followup = fn req, _ ->
      msg = Entry.new(:user, %{"text" => "Other task"}, meta: %{"synthetic" => true})
      {:ok, %{req | entries: req.entries ++ [msg]}}
    end

    base = Harness.append_hooks(Harness.new(), prepare_next_turn: followup)
    {:ok, h} = Harness.assemble(base, [{RelationsMemory, c.opts}])
    {result, [request]} = run(c, @task, [Scripted.complete("ok")], harness: h)
    assert receipt(c, result)["outcome"] == "no_query"
    assert context_text(request) == ""
  end

  test "derived observations cannot become new passive evidence" do
    refute Capture.eligible?(
             Entry.new(:tool_result, %{"name" => "agent_memory", "output" => "old"})
           )

    refute Capture.eligible?(
             Entry.new(:tool_result, %{
               "name" => "lookup",
               "output" => "old",
               "metadata" => %{"evidence_origin" => "derived"}
             })
           )

    refute Capture.eligible?(Entry.new(:user, %{"text" => "old"}, meta: %{"synthetic" => true}))
  end

  test "cancelling a pending lookup stops its worker before any provider dispatch", c do
    parent = self()

    blocked =
      Keyword.put(c.opts, :authorize, fn _ ->
        send(parent, {:authorizing, self()})
        Process.sleep(:infinity)
      end)

    provider = Scripted.new([])
    {:ok, session} = Lemieux.start_session(normal_opts(c, provider, harness: harness(blocked)))
    :ok = Session.prompt(session, @task)
    assert_receive {:authorizing, worker}
    monitor = Process.monitor(worker)
    :ok = Session.cancel(session)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert Scripted.requests(provider) == []
    GenServer.stop(session)
  end

  defp capture(_session, %{type: :user, payload: %{"text" => @first}}),
    do: {:keep, @first, %{id: "queue-v1", subject: "queue"}}

  defp capture(_session, %{type: :user, payload: %{"text" => @correction}}),
    do: {:keep, @correction, %{id: "queue-v2", subject: "queue", supersedes: "queue-v1"}}

  defp capture(_session, %{type: :user, payload: %{"text" => @unrelated}}),
    do: {:keep, @unrelated, %{id: "garden", subject: "garden"}}

  defp capture(_session, %{type: :tool_result, payload: %{"name" => "read", "output" => output}}),
    do: {:keep, hd(String.split(output, ";")), %{id: "tool-queue", subject: "queue"}}

  defp capture(_, _), do: :skip

  defp seed(c),
    do: Enum.each([@first, @correction, @unrelated], &run(c, &1, [Scripted.complete("Recorded")]))

  defp harness(opts) do
    {:ok, harness} = Harness.assemble(Harness.new(), [{RelationsMemory, opts}])
    harness
  end

  defp run(c, prompt, turns, extra \\ []) do
    provider = Scripted.new(turns)
    {:ok, result} = Lemieux.run(prompt, normal_opts(c, provider, extra))
    assert result.stop_reason == :stop
    {result, Scripted.requests(provider)}
  end

  defp normal_opts(c, provider, extra),
    do:
      Keyword.merge(
        [
          store: c.store,
          supervisor: c.supervisor,
          model: "test:scripted",
          system: nil,
          tools: [],
          provider: provider,
          harness: harness(c.opts)
        ],
        extra
      )

  defp context_text(request) do
    case Enum.find(
           request.entries,
           &(&1.type == :user && &1.payload["source"] == "relations.memory")
         ) do
      nil -> ""
      entry -> entry.payload["text"]
    end
  end

  defp receipt(c, result), do: c |> receipts(result) |> List.last()

  defp receipts(c, result),
    do:
      for(
        %{type: :extension_state, payload: %{"namespace" => "relations.memory", "value" => value}} <-
          result.entries,
        do: resolve(c, value)
      )

  defp resolve(c, receipt) do
    {:ok, evidence} = RelationsMemory.Receipts.read(c.opts[:receipts], receipt)
    Map.merge(receipt, evidence)
  end
end
