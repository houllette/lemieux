defmodule Lemieux.Extensions.Continuity.RecallTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ContinuityFixtures

  alias Lemieux.{Contract, Entry, Harness, Memory, Request, Session, Transcript}
  alias Lemieux.Extensions.{AgentMemory, Continuity, Planning, SourceMemory, Workflow}
  alias Lemieux.Extensions.SourceMemory.{Capture, Index}
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir
  @namespace "continuity.recall"

  # Reopen the journal alongside the on-disk index in the recovery case.
  # A slow journal write can exhaust the receipt deadline in policy tests.
  setup c do
    if c[:disk_index], do: setup_host(c), else: setup_memory_host(c)
  end

  setup c do
    {:ok, policy} =
      Agent.start_link(fn -> %{grant: {:ok, c.scope, "grant-1", nil}, task: :export} end)

    {:ok, approvals} = Agent.start_link(fn -> %{} end)

    approve = fn _, entry ->
      attrs = Agent.get(approvals, &Map.get(&1, entry.payload["text"]))
      if attrs, do: {:keep, c.scope, attrs}, else: :skip
    end

    {index, capture} = start_capture(c, approve)

    authorize = fn session ->
      if session == c.id, do: Agent.get(policy, & &1.grant), else: :deny
    end

    focus = fn query, context ->
      if query == c.task and context.scope == c.scope and Agent.get(policy, & &1.task) == :export,
        do: {:ok, [c.key]},
        else: :skip
    end

    Agent.update(approvals, &Map.put(&1, c.original, %{key: c.key, excerpt: c.original}))

    %{
      index: index,
      capture: capture,
      approve: approve,
      approvals: approvals,
      policy: policy,
      options: [authorize: authorize, focus: focus, capture: capture, timeout_ms: 5_000]
    }
  end

  test "planning and review skip optional write-capable memory without masking real denials", c do
    options =
      Keyword.merge(c.options, focus: :local, capture: nil, agent_memory: [mode: :session])

    {session, provider} =
      open(c, answers(3), extensions: [Planning, {Continuity, options}, Workflow])

    Agent.update(c.policy, &%{&1 | grant: :deny})

    for phase <- ~w(planning review) do
      assert {:ok, _} = Workflow.enter(session, phase)
      prompt = say(session, c.task)
      receipt = verified(session)
      assert receipt["trigger_id"] == prompt.id
      assert receipt["reason"] == "workflow_restricted"
      assert receipt["outcome"] == "unqualified"
      assert receipt["added_bytes"] == 0
      refute receipt["delivered"]

      refute Enum.any?(
               List.last(Scripted.requests(provider)).tools,
               &(Lemieux.Tool.name(&1) == "agent_memory")
             )
    end

    assert {:ok, _} = Workflow.enter(session, "idle")
    assert_withheld_after(session, provider, c.task, c.original, "unauthorized")
    GenServer.stop(session)
  end

  @tag :disk_index
  test "two real cuts and authenticated resume deliver one pinned citation without a memory tool",
       c do
    {source, _} = write(c, c.summary)
    c = restart_capture(c)
    {session, provider} = reader(c, [Scripted.complete(c.original)])
    assert {:ok, _} = Capture.recover(c.capture, c.id)
    [request] = requests_after(session, provider, c.task)
    assert request.tools == []
    assert [quote] = injected(request)
    assert quote =~ c.original
    assert quote =~ c.id
    assert quote =~ source.id
    assert length(:binary.matches(input(request), c.original)) == 1
    assert request.system =~ "Follow the current request."
    refute Enum.any?(request.entries, &(&1.id == source.id))
    receipt = verified(session)
    assert receipt["delivered"]
    assert receipt["reason"] == "active_task"
    assert receipt["outcome"] == "selected"
    assert is_integer(receipt["latency_us"]) and receipt["latency_us"] > 0
    assert [ref] = receipt["sources"]
    assert ref["session_id"] == c.id
    assert ref["entry_id"] == source.id
    assert ref["revision"] == Contract.sha256(Entry.encode!(source))
    refute JSON.encode!(receipt) =~ c.original
    plain = %{request | entries: tl(request.entries)}
    assert Request.input_bytes(request) - Request.input_bytes(plain) == receipt["added_bytes"]
    assert {:ok, nil} = SourceMemory.receipt(session)
    assert {:ok, nil} = SourceMemory.receipt(session, "agent_memory.recall")

    assert :ok = Index.forget(c.index, c.scope, source.id)
    GenServer.stop(session)
    c = restart_capture(c)
    {session, provider} = reader(c, answers(5))
    assert {:ok, _} = Capture.recover(c.capture, c.id)
    assert_withheld_after(session, provider, c.task, c.original, "not_found")
    assert cut(session) == "ok"
    for later <- Scripted.requests(provider), do: refute(input(later) =~ c.original)

    last =
      Session.snapshot(session).entries |> Enum.filter(&(&1.type == :compaction)) |> List.last()

    assert %{"sources" => [], "previous" => nil} = last.payload["provenance"]
    GenServer.stop(session)
  end

  test "an authenticated local checkpoint can supply focus without a capture process", c do
    {session, _} = start(c, answers(5), [capture: nil], subscriber: nil)
    source = say(session, c.original)
    row = record(c, session, source)
    cut(session)
    GenServer.stop(session)

    {resumed, provider} = reader(c, answers(2), [capture: nil], subscriber: nil)
    say(resumed, c.task)
    assert [quote] = injected(hd(Scripted.requests(provider)))
    assert quote =~ row["revision"]
    assert verified(resumed)["delivered"]
    assert :ok = withdraw(c, resumed, source)
    assert_withheld_after(resumed, provider, c.task, c.original, "not_found")
    GenServer.stop(resumed)
  end

  test "an explicit project batch wins over session focus and keeps its own read grant", c do
    {source, _} = write(c)
    {:ok, access} = Agent.start_link(fn -> :allow end)
    permit = fn _, _, _ -> Agent.get(access, & &1) end

    {:ok, memory} =
      Memory.new(
        directory: Path.join(c.tmp_dir, "decisions"),
        scope: {:project, c.scope},
        authorize: permit
      )

    {:ok, row} =
      Memory.record(memory, {c.id, source}, %{key: "export.mode", excerpt: "use amber"})

    project = [mode: :project, memory: memory, recall_keys: ["export.mode"]]
    {session, provider} = reader(c, answers(2), agent_memory: project)
    say(session, c.task)
    assert [quote] = injected(hd(Scripted.requests(provider)))
    assert quote =~ row["revision"]
    assert quote =~ "export.mode"
    refute quote =~ c.key
    assert verified(session)["reason"] == "explicit_keys"

    Agent.update(access, fn _ -> :deny end)
    assert_withheld_after(session, provider, c.task, c.original, "unauthorized")
    GenServer.stop(session)
  end

  test "unrelated, ambiguous, wrong project, denied and rotated focus never select by job number",
       c do
    write(c, c.summary)
    {session, provider} = reader(c, answers(5))
    assert_withheld_after(session, provider, c.unrelated, c.original, "unqualified")

    Agent.update(c.policy, &%{&1 | task: :ambiguous})
    assert_withheld_after(session, provider, c.task, c.original, "unqualified")

    for {grant, outcome} <- [
          {{:ok, c.other, "grant-1", nil}, "unqualified"},
          {:deny, "unauthorized"},
          {{:error, :capture_pending}, "capture_pending"}
        ] do
      Agent.update(c.policy, &%{&1 | task: :export, grant: grant})
      assert_withheld_after(session, provider, c.task, c.original, outcome)
    end

    GenServer.stop(session)
  end

  test "a source removed by a hook has no positive cut, and visible evidence is never doubled",
       c do
    {session, provider} = start(c, answers(2))
    source = say(session, c.original)
    last = last_request_after(session, provider, c.task)
    assert injected(last) == []
    assert verified(session)["outcome"] == "already_visible"
    assert verified(session)["delivered"]
    GenServer.stop(session)

    hide = fn request, _ ->
      {:ok, %{request | entries: Enum.reject(request.entries, &(&1.id == source.id))}}
    end

    base = Harness.append_hooks(Harness.new(tools: []), prepare_next_turn: hide)
    {reader, provider} = reader(c, answers(1), [], base: base)
    assert_withheld_after(reader, provider, c.task, c.original, "unauthorized")
    GenServer.stop(reader)
  end

  test "focus sees only an authenticated binding and cannot switch grants during selection", c do
    write(c)
    parent = self()

    rotate = fn _, bound ->
      send(parent, {:selected, bound.epoch})
      Agent.update(c.policy, &%{&1 | grant: {:ok, c.scope, "grant-2", nil}})
      {:ok, [c.key]}
    end

    {session, provider} = reader(c, answers(2), focus: rotate)
    say(session, c.task)
    assert_receive {:selected, "grant-1"}
    assert_withheld(session, provider, c.original, "stale")

    Agent.update(c.policy, &%{&1 | grant: {:ok, "", "invalid", nil}})
    assert_withheld_after(session, provider, c.task, c.original, "unavailable")
    refute_received {:selected, _}
    GenServer.stop(session)
  end

  test "an answer that echoed an injection cannot carry the old grant into a new request", c do
    write(c, c.summary)
    {session, provider} = reader(c, [Scripted.complete(c.original)] ++ answers(2))
    say(session, c.task)
    assert [_] = injected(hd(Scripted.requests(provider)))
    Agent.update(c.policy, &%{&1 | grant: {:ok, c.scope, "replacement", nil}})

    assert_withheld_after(session, provider, c.unrelated, c.original, "unqualified")
    last = last_request_after(session, provider, c.task)
    assert [_] = injected(last)
    assert length(:binary.matches(input(last), c.original)) == 1
    GenServer.stop(session)
  end

  test "a cut between two answers preserves the retained answer's dependency on the first", c do
    {source, _} = write(c)
    echo = "The export should still be amber"

    script =
      [Scripted.complete(c.original)] ++ answers(2) ++ [Scripted.complete(echo)] ++ answers(1)

    {session, provider} = reader(c, script)
    say(session, c.task)
    assert [_] = injected(hd(Scripted.requests(provider)))
    assert cut(session) == "ok"

    # The retained answer saw the first answer, without a citation of its
    # own. The new cut removed the first answer from the visible tail.
    [first, _, _, last, _summary] = Scripted.requests(provider)
    assert input(first) =~ c.original
    assert input(last) =~ c.original
    assert injected(last) == []
    GenServer.stop(session)

    {session, provider} = reader(c, answers(6))
    say(session, c.unrelated)
    before = hd(Scripted.requests(provider))
    assert input(before) =~ echo
    refute input(before) =~ c.original

    assert :ok = Index.forget(c.index, c.scope, source.id)
    say(session, c.unrelated)
    assert cut(session) == "ok"

    for later <- tl(Scripted.requests(provider)), do: refute(input(later) =~ echo)
    GenServer.stop(session)
  end

  test "several pinned spans in one compacted entry form one required batch", c do
    key = "job.17.number"
    spans = [%{key: c.key, excerpt: "use amber"}, %{key: key, excerpt: "job 17"}]
    Agent.update(c.approvals, &Map.put(&1, c.original, spans))
    {source, _} = write(c)
    {session, provider} = reader(c, answers(1), recall_keys: [key, c.key], required: true)
    say(session, c.task)
    assert [block] = injected(hd(Scripted.requests(provider)))
    assert block =~ "use amber" and block =~ "job 17"
    assert Enum.map(verified(session)["sources"], & &1["entry_id"]) == [source.id, source.id]
    GenServer.stop(session)
  end

  test "cleared sources and a copied prefix stay out even with the parent's scope", c do
    write(c)
    {:ok, fork} = Transcript.fork(c.store, c.id)
    authorize = fn _ -> {:ok, c.scope, "grant-1", nil} end
    assert {:ok, _} = Capture.recover(c.capture, fork)
    {child, child_provider} = reader(c, answers(1), [authorize: authorize], resume: fork)
    assert_withheld_after(child, child_provider, c.task, c.original, "not_found")
    GenServer.stop(child)

    {session, provider} = reader(c, answers(1))
    assert {:ok, _} = Session.clear(session)
    assert_withheld_after(session, provider, c.task, c.original, "unauthorized")
    GenServer.stop(session)
  end

  test "a pending correction cannot leak the earlier quote and recovery selects the corrected citation",
       c do
    {source, _} = write(c)

    Agent.update(
      c.approvals,
      &Map.put(&1, c.corrected, %{key: c.key, excerpt: c.corrected, supersedes: [source.id]})
    )

    {session, provider} = reader(c, answers(2), [], subscriber: nil)
    correction = say(session, c.corrected)
    assert_withheld_after(session, provider, c.task, c.original, "capture_pending")
    assert :ok = Session.subscribe(session, c.capture)
    assert {:ok, _} = Capture.recover(c.capture, c.id)
    GenServer.stop(session)

    {resumed, provider} = reader(c, answers(5))
    cut(resumed)
    [quote] = injected(last_request_after(resumed, provider, c.task))
    assert quote =~ c.corrected and quote =~ correction.id
    refute quote =~ c.original
    assert verified(resumed)["delivered"]
    GenServer.stop(resumed)
  end

  test "optional timeout, absent capture worker, stale pins and an explicit miss add zero bytes",
       c do
    write(c)
    slow = fn _, _ -> Process.sleep(:timer.minutes(1)) end
    stale = fn _, _ -> {:ok, [c.key], [String.duplicate("0", 64)]} end

    for {options, outcome} <- [
          {[timeout_ms: 50, focus: slow], "timeout"},
          {[focus: stale], "stale"},
          {[recall_keys: ["missing"]], "not_found"},
          {[capture: :absent_capture_worker], "source_failed"}
        ] do
      {session, provider} = reader(c, answers(1), options)
      assert_withheld_after(session, provider, c.task, c.original, outcome)
      GenServer.stop(session)
    end
  end

  @tag :capture_log
  test "each required batch is exclusive and denied as a unit on miss, stale pin or insufficient allowance",
       c do
    write(c)

    for {opts, outcome} <- [
          {[recall_keys: [c.key, "absent"]], "not_found"},
          {[recall_revisions: [String.duplicate("0", 64)]], "stale"},
          {[max_bytes: 64], "over_budget"},
          {[max_tokens: 5], "over_budget"},
          {[max_cost_usd: 0.00001, input_usd_per_million: 20], "over_budget"}
        ] do
      policy = Keyword.merge([recall_keys: [c.key], required: true], opts)
      {session, provider} = reader(c, [], policy)
      assert {:ok, %{stop_reason: :hook_failed}} = Session.await(session, c.task)
      assert Scripted.requests(provider) == []

      assert {:ok, %{"outcome" => ^outcome, "added_bytes" => 0, "required" => true}} =
               SourceMemory.receipt(session, @namespace)

      GenServer.stop(session)
    end
  end

  @tag :capture_log
  test "removing or rewriting required evidence after preparation refuses dispatch", c do
    write(c)
    owner = self()

    for edit <- [:remove, :replace] do
      rewrite = fn %{entries: [quote | rest]} = request, _ ->
        %{"source" => "source_memory"} = quote.payload
        send(owner, {:edited, edit, quote.id})
        replacement = %{quote | payload: %{"text" => "altered"}}
        {:ok, %{request | entries: if(edit == :remove, do: rest, else: [replacement | rest])}}
      end

      {session, provider} =
        reader(c, [], [required: true, recall_keys: [c.key]], after_hook: rewrite)

      assert {:ok, %{stop_reason: :hook_failed}} = Session.await(session, c.task)
      assert Scripted.requests(provider) == []
      assert_received {:edited, ^edit, id}

      assert {:ok,
              %{"outcome" => "selected", "keys" => [key], "context_entry_id" => ^id} = receipt} =
               SourceMemory.receipt(session, @namespace)

      assert key == c.key

      assert {:ok, %{"delivered" => false}} =
               Memory.receipt(session, receipt["request_id"], @namespace)

      GenServer.stop(session)
    end
  end

  @tag :capture_log
  test "an automatic cut after preparation rechecks required keys before the first dispatch", c do
    {session, provider, source} = preflight(c, :initial, answers(2))
    assert [summary, ordinary] = requests_after(session, provider, c.task)
    assert summary.system =~ "summarising"
    assert [quote] = injected(ordinary)
    assert quote =~ source.id
    assert verified(session)["delivered"]
    assert_receive {:preflight, id}
    assert {:ok, %{"delivered" => false}} = Memory.receipt(session, id, @namespace)
    GenServer.stop(session)
  end

  @tag :capture_log
  test "a compaction while retrying still pins the first dispatched citation", c do
    {session, provider, source} = preflight(c, :retry, [Scripted.stream_timeout()] ++ answers(2))
    assert [first, summary, ordinary] = requests_after(session, provider, c.task)
    assert summary.system =~ "summarising"
    assert [quote] = injected(ordinary)
    assert quote =~ source.id
    assert injected(first) == [quote]
    assert %{"delivered" => true, "outcome" => "reused"} = verified(session)
    assert_receive {:preflight, id}
    assert {:ok, %{"delivered" => false}} = Memory.receipt(session, id, @namespace)
    GenServer.stop(session)
  end

  @tag :capture_log
  test "an interrupted preparation cannot retain a grant revoked by the time the cut ends", c do
    revoke = fn _ ->
      Agent.update(c.policy, &%{&1 | grant: :deny})
      Scripted.complete("Now stale")
    end

    {session, provider, _source} = preflight(c, :initial, [revoke])
    assert {:ok, %{stop_reason: :hook_failed}} = Session.await(session, c.task)
    assert [summary] = Scripted.requests(provider)
    assert summary.system =~ "summarising"
    assert_receive {:preflight, id}
    assert {:ok, %{"delivered" => false}} = Memory.receipt(session, id, @namespace)
    GenServer.stop(session)
  end

  @tag :capture_log
  test "a required grant is rechecked after a failed tool and a retry reuses only confirmed evidence",
       c do
    write(c)
    retry = [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]

    script = [
      Scripted.tool_call("bad", "absent", %{}),
      Scripted.stream_timeout(),
      Scripted.complete("done")
    ]

    {session, provider} =
      reader(c, script, [recall_keys: [c.key], required: true], provider_retry: retry)

    [first, wave, retried] = requests_after(session, provider, c.task)
    assert [_] = injected(first)
    assert Enum.any?(wave.entries, &(&1.type == :tool_result and &1.payload["error"]))
    assert injected(wave) == injected(first)
    assert injected(retried) == injected(first)

    assert %{"outcome" => "reused", "delivered" => true, "reason" => "explicit_keys"} =
             verified(session)

    GenServer.stop(session)
  end

  @tag :capture_log
  test "withdrawal during a failed attempt blocks its required retry", c do
    {source, _} = write(c)

    revoke = fn _ ->
      :ok = Index.forget(c.index, c.scope, source.id)
      Scripted.stream_timeout()
    end

    {session, provider} =
      reader(c, [revoke], [recall_keys: [c.key], required: true],
        provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
      )

    assert {:ok, %{stop_reason: :hook_failed}} = Session.await(session, c.task)
    assert [first] = Scripted.requests(provider)
    assert [_] = injected(first)

    assert {:ok, %{"added_bytes" => 0, "required" => true, "outcome" => "not_found"}} =
             SourceMemory.receipt(session, @namespace)

    GenServer.stop(session)
  end

  @tag :capture_log
  test "a different visible revision cannot satisfy a required batch during a tool wave", c do
    {source, _} = write(c)

    change = fn request ->
      prompt = Enum.find(request.entries, &(&1.payload["text"] == c.task))

      :ok =
        Index.put(c.index, c.scope, c.id, prompt, %{
          key: c.key,
          excerpt: c.task,
          supersedes: [source.id]
        })

      Scripted.tool_call("failed", "absent", %{})
    end

    {session, provider} = reader(c, [change], required: true, recall_keys: [c.key])
    assert {:ok, %{stop_reason: :hook_failed}} = Session.await(session, c.task)
    assert [_] = Scripted.requests(provider)

    assert {:ok, %{"outcome" => "stale", "added_bytes" => 0}} =
             SourceMemory.receipt(session, @namespace)

    GenServer.stop(session)
  end

  @tag :capture_log
  test "even an optional quote cannot dispatch if a concurrent writer wins the receipt", c do
    write(c)
    owner = self()

    pause = fn _, _ ->
      send(owner, {:selecting, self()})

      receive do
        :resume -> {:ok, [c.key]}
      after
        :timer.minutes(1) -> :skip
      end
    end

    {session, provider} = reader(c, [], focus: pause, timeout_ms: 10_000)
    task = Task.async(fn -> Session.await(session, c.task) end)
    assert_receive {:selecting, worker}
    {:ok, doc} = Session.document(session, @namespace)
    assert {:ok, _} = Session.put_document(session, @namespace, doc.revision, %{"won" => true})
    send(worker, :resume)
    assert {:ok, %{stop_reason: :hook_failed}} = Task.await(task)
    assert {:ok, %{"won" => true}} = SourceMemory.receipt(session, @namespace)
    assert Scripted.requests(provider) == []
    GenServer.stop(session)
  end

  test "a combined memory tool cannot read after the session grant is withdrawn", c do
    {source, _} = write(c)

    attempt = fn _ ->
      Agent.update(c.policy, &%{&1 | grant: :deny})
      args = %{"action" => "recall", "key" => c.key, "lifetime" => "session"}
      Scripted.tool_call("denied", "agent_memory", args)
    end

    {session, _} = reader(c, [attempt] ++ answers(1), agent_memory: [mode: :session])
    record(c, session, source)
    say(session, c.unrelated)
    result = Enum.find(Session.snapshot(session).entries, &(&1.type == :tool_result))

    assert %{
             "call_id" => "denied",
             "name" => "agent_memory",
             "error" => true,
             "outcome" => "denied",
             "output" => "denied: memory access denied"
           } = result.payload

    refute result.payload["output"] =~ c.original
    GenServer.stop(session)
  end

  test "combined agent memory has one tool, one allowance and no competing selection", c do
    {source, _} = write(c)
    opts = [agent_memory: [mode: :session]]
    {session, provider} = reader(c, answers(1), opts)
    record(c, session, source)
    [request] = requests_after(session, provider, c.task)
    assert ["agent_memory"] == Enum.map(request.tools, &Lemieux.Tool.name/1)
    assert [_] = injected(request)
    assert verified(session)["delivered"]
    assert {:ok, nil} = SourceMemory.receipt(session, "agent_memory.recall")
    GenServer.stop(session)

    {session, provider} = reader(c, answers(1), Keyword.put(opts, :max_bytes, 32))
    say(session, c.task)
    assert injected(hd(Scripted.requests(provider))) == []
    assert verified(session)["outcome"] == "over_budget"
    GenServer.stop(session)
  end

  test "a combined project tool can deliver a live result but cannot replay it after withdrawal",
       c do
    {:ok, memory} =
      Memory.new(directory: Path.join(c.tmp_dir, "decisions"), scope: {:project, c.scope})

    source = Entry.new(:user, %{"text" => c.original})
    {:ok, _} = Memory.record(memory, {"previous", source}, %{key: c.key, excerpt: c.original})
    args = %{"action" => "recall", "key" => c.key, "lifetime" => "project"}

    calls =
      [Scripted.tool_call("live", "agent_memory", args), Scripted.complete(c.original)] ++
        answers(5)

    {session, provider} = start(c, calls, agent_memory: [mode: :project, memory: memory])
    [_, live] = requests_after(session, provider, c.unrelated)
    assert [result] = Enum.filter(live.entries, &(&1.type == :tool_result))
    assert %{"call_id" => "live", "error" => false} = result.payload
    assert result.payload["output"] =~ c.original
    :ok = Memory.forget(memory, c.key, source.id)
    [_, _, withdrawn] = requests_after(session, provider, c.unrelated)
    assert [redacted] = Enum.filter(withdrawn.entries, &(&1.type == :tool_result))
    assert redacted.id == result.id
    assert redacted.meta["continuity_withheld"]
    cut(session)
    for later <- Enum.drop(Scripted.requests(provider), 2), do: refute(input(later) =~ c.original)
    GenServer.stop(session)
  end

  test "large original and hook-added tool results never reach the lookup worker", c do
    parent = self()
    write(c)

    grow = fn req, _ ->
      extra =
        Entry.new(:tool_result, %{
          "output" => String.duplicate("z", 1_234_567),
          "name" => "read",
          "call_id" => "big"
        })

      {:ok, %{req | entries: [extra | req.entries]}}
    end

    check = fn _, _ ->
      {:binary, binaries} = Process.info(self(), :binary)
      send(parent, {:copied, Enum.any?(binaries, &(elem(&1, 1) >= 1_234_567))})
      {:ok, [c.key]}
    end

    base = Harness.append_hooks(Harness.new(tools: []), prepare_next_turn: grow)
    {session, provider} = reader(c, answers(2), [focus: check], base: base)
    say(session, String.duplicate("x", 1_234_568), authored_ranges: [])
    assert [_] = injected(last_request_after(session, provider, c.task))
    assert_receive {:copied, copied}
    refute copied
    GenServer.stop(session)
  end

  test "invalid configurations and ambiguous co-mounts cannot silently install two planners", c do
    for opts <- [
          [required: true],
          [capture: true],
          [max_bytes: false],
          [max_tokens: false],
          [agent_memory: [mode: :project, directory: c.tmp_dir, automatic_recall: true]],
          [max_cost_usd: 1],
          [recall_keys: List.duplicate("same", 2)],
          [recall_revisions: [String.duplicate("0", 64)]],
          [recall_keys: [c.key], recall_revisions: ["bad"]]
        ] do
      assert {:error, {Continuity, _}} =
               Harness.assemble(Harness.new(), [{Continuity, Keyword.merge(c.options, opts)}])
    end

    for pair <- [
          [{Continuity, c.options}, {AgentMemory, mode: :session}],
          [{AgentMemory, mode: :session}, {Continuity, c.options}]
        ] do
      assert_raise ArgumentError, ~r/agent_memory/, fn ->
        Harness.assemble(Harness.new(), pair)
      end
    end
  end

  defp preflight(c, stage, script) do
    {source, _} = write(c)
    {session, _} = reader(c, answers(4))
    for n <- 1..4, do: say(session, "Earlier turn #{n}")
    GenServer.stop(session)

    owner = self()

    grow = fn request, ctx ->
      if (stage == :initial or not is_nil(ctx.retry)) and
           Enum.count(request.entries, &(&1.type == :user)) >= 5 do
        send(owner, {:preflight, ctx.request_id})
        {:ok, %{request | system: String.duplicate("x", 35_000)}}
      else
        {:ok, request}
      end
    end

    {session, provider} =
      reader(c, script, [recall_keys: [c.key], required: true],
        auto_compaction: true,
        context_window: 10_000,
        compact_at: 0.8,
        after_hook: grow,
        provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
      )

    {session, provider, source}
  end

  defp start_capture(c, approve) do
    opts = if c[:disk_index], do: [path: Path.join(c.tmp_dir, "index")], else: []
    index = start_supervised!({Index, opts})

    capture =
      start_supervised!({Capture, store: c.store, index: index, approve: approve, tools: []})

    {index, capture}
  end

  defp restart_capture(c) do
    stop_supervised!(Capture)
    stop_supervised!(Index)
    {index, capture} = start_capture(c, c.approve)
    %{c | index: index, capture: capture, options: Keyword.put(c.options, :capture, capture)}
  end

  defp write(c, summary \\ "Export discussed") do
    script =
      answers(4) ++ [Scripted.complete(summary)] ++ answers(3) ++ [Scripted.complete(summary)]

    {session, provider} = start(c, script)
    source = say(session, c.original)
    assert cut(session) == summary
    assert cut(session) == summary
    assert Session.summarized_entry_ids(session, [source.id]) == [source.id]
    assert length(Scripted.requests(provider)) == 9
    assert Enum.all?(Scripted.requests(provider), &(&1.tools == [] and injected(&1) == []))
    GenServer.stop(session)
    {source, provider}
  end

  defp reader(c, script, opts \\ [], session_opts \\ []) do
    start(c, script, opts, Keyword.put_new(session_opts, :resume, c.id))
  end

  defp start(c, script, opts \\ [], session_opts \\ []) do
    extensions = [{Continuity, Keyword.merge(c.options, opts)}]

    open(
      c,
      script,
      [extensions: extensions] ++ Keyword.put_new(session_opts, :subscriber, c.capture)
    )
  end
end
