defmodule Lemieux.Extensions.AgentMemoryTest do
  use ExUnit.Case, async: true
  alias Lemieux.Extensions.{AgentMemory, SourceMemory}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.RequestSnapshot
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Transcript
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @old "Prepare nightly exports with quartz."
  @new "Prepare nightly exports with amber."
  @key "export.format"

  setup %{tmp_dir: dir} do
    runtime = SessionFixtures.new_runtime()

    %{
      dir: dir,
      index: Path.join(dir, "memory"),
      runtime: runtime,
      store: Store.JSONL.new(Path.join(dir, "sessions"))
    }
  end

  test "a real writer saves a cited project phrase, a fresh run queries it, and explicit keys are passive",
       c do
    {writer, _} = run(c, @old, [memory("record", "project", excerpt: @old), done()])
    source = Enum.find(writer.entries, &(&1.type == :user))
    assert result(writer)["recorded"]["entry_id"] == source.id

    {reader, [first, second]} = run(c, "Prepare export", [memory("recall", "project"), done()])
    refute has_injection?(first)
    assert result(reader)["historical_evidence"]["excerpt"] == @old
    assert result(reader)["historical_evidence"]["entry_id"] == source.id
    assert result(reader)["historical_evidence"]["session_id"] == writer.session_id
    assert Enum.any?(second.entries, &(&1.type == :tool_result and &1.payload["output"] =~ @old))

    {qualified, [req]} = run(c, "Prepare export", [done()], recall_keys: [@key])
    assert has_injection?(req)

    assert [receipt] = receipts(qualified)

    snapshot = Enum.find(qualified.entries, &(&1.type == :request))
    assert SourceMemory.delivered?(receipt, snapshot.payload)
    assert [%{"entry_id" => id}] = receipt["sources"]
    assert id == source.id

    {_, [missing]} = run(c, "Make report", [done()], recall_keys: [@key, "report.title"])
    refute has_injection?(missing)
  end

  test "the agent can correct a project decision or withdraw the exact source", c do
    {writer, _} = run(c, @old, [memory("record", "project", excerpt: @old), done()])
    old_id = result(writer)["recorded"]["entry_id"]
    {blind, _} = run(c, @new, [memory("record", "project", excerpt: @new), done()])
    assert tool_result(blind)["error"]

    {changed, _} =
      run(c, @new, [memory("record", "project", excerpt: @new, previous_entry_id: old_id), done()])

    id = result(changed)["recorded"]["entry_id"]
    assert is_binary(id) and id != old_id

    {reader, _} =
      run(c, "Forget it", [memory("forget", "project", previous_entry_id: id), done()])

    assert result(reader)["forgotten"] == @key
    {_, [req]} = run(c, "Prepare export", [done()], recall_keys: [@key])
    refute has_injection?(req)
  end

  test "after compaction, recall dispatches the decision without copying retained tool output into the worker",
       c do
    parent = self()
    # A distinctive ref-counted binary lets us detect the copy without relying
    # on the VM's heap growth or garbage collection schedule.
    grow = fn req, _ ->
      output = String.duplicate("z", 1_234_567)

      entry =
        Lemieux.Entry.new(:tool_result, %{
          "output" => output,
          "name" => "read",
          "call_id" => "big"
        })

      {:ok, %{req | entries: [entry | req.entries]}}
    end

    check = fn
      %{arguments: %{"action" => "recall"}}, _ ->
        {:binary, binaries} = Process.info(self(), :binary)
        send(parent, {:copied, Enum.any?(binaries, &(elem(&1, 1) == 1_234_567))})
        :allow

      _, _ ->
        :allow
    end

    base =
      Harness.append_hooks(Harness.new(tools: []),
        prepare_next_turn: grow,
        before_tool_call: check
      )

    {:ok, h} = Harness.assemble(base, [{AgentMemory, [mode: :session]}])

    provider =
      Scripted.new([memory("record", "session", excerpt: @old) | List.duplicate(done(), 6)])

    {:ok, session} = Lemieux.start_session(Keyword.put(opts(c, provider, []), :harness, h))
    {:ok, _} = Session.await(session, @old)
    for prompt <- ~w(check order print), do: assert({:ok, _} = Session.await(session, prompt))
    assert {:ok, _} = Session.compact(session)
    assert {:ok, result} = Session.await(session, "Prepare the export.")
    assert has_injection?(List.last(Scripted.requests(provider)))

    receipt = List.last(receipts(result))

    snapshot = List.last(for e <- result.entries, e.type == :request, do: e.payload)
    assert SourceMemory.delivered?(receipt, snapshot)
    assert_receive {:copied, copied}
    refute copied
    GenServer.stop(session)
  end

  test "a session quote survives compaction and resume, but neither fresh nor forked sessions inherit it",
       c do
    provider =
      Scripted.new(
        [memory("record", "session", excerpt: @old), done()] ++ List.duplicate(done(), 10)
      )

    {:ok, session} = Lemieux.start_session(opts(c, provider, mode: :session))
    {:ok, writer} = Session.await(session, @old)
    id = result(writer)["recorded"]["entry_id"]
    assert %{id: ^id} = Enum.find(writer.entries, &(&1.type == :user))
    refute Enum.any?(Scripted.requests(provider), &has_injection?/1)

    for pass <- 1..2 do
      for prompt <- ["Check labels", "Order labels", "Print labels"],
          do: assert({:ok, _} = Session.await(session, "#{prompt}, pass #{pass}"))

      assert {:ok, %{summary: "ack"}} = Session.compact(session)
      assert {:ok, _} = Session.await(session, "Prepare the export.")
      req = List.last(Scripted.requests(provider))
      refute Enum.any?(req.entries, &(&1.id == id))
      assert has_injection?(req)
      assert Session.summarized_entry_ids(session, [id]) == [id]
    end

    session_id = SessionFixtures.stop_and_return_id(session)

    {:ok, fork} = Transcript.fork(c.store, session_id)

    [parent, child] =
      for origin <- [session_id, fork] do
        provider = Scripted.new([memory("recall", "session"), done()])
        options = [resume: origin] ++ opts(c, provider, mode: :session)
        {:ok, resumed} = Lemieux.resume_session(options)
        {:ok, outcome} = Session.await(resumed, "Restore setting")
        GenServer.stop(resumed)
        tool_result(outcome)
      end

    assert %{"error" => false, "structured_content" => recalled} = parent
    assert %{"entry_id" => ^id, "excerpt" => @old} = recalled["historical_evidence"]

    {fresh, _} = run(c, "Restore", [memory("recall", "session"), done()], mode: :session)

    for missing <- [child, tool_result(fresh)] do
      assert %{"error" => true, "output" => "agent_memory: not_found"} = missing
      assert is_nil(missing["structured_content"])
    end

    refute File.exists?(c.index)
  end

  test "session mode rejects durable writes, invented text, and capture of copied fork history",
       c do
    for {scope, value} <- [{"project", @old}, {"session", @new}] do
      {reader, _} =
        run(c, @old, [memory("record", scope, excerpt: value), done()], mode: :session)

      assert tool_result(reader)["error"]
    end

    {writer, _} = run(c, @old, [done()])
    {:ok, fork} = Transcript.fork(c.store, writer.session_id)
    provider = Scripted.new([memory("record", "project", excerpt: @old), done()])
    {:ok, session} = Lemieux.resume_session([resume: fork] ++ opts(c, provider, []))
    {:ok, result} = Session.await(session, "Save the previous decision")
    assert tool_result(result)["error"]
    assert {:error, :not_found} = Storage.recall({:project, c.index}, @key)
  end

  test "only a quoted successful read is a session observation and it requires explicit recall",
       c do
    File.write!(Path.join(c.dir, "report.txt"), @old)

    provider =
      Scripted.new([
        Scripted.tool_call("read-a", "read", %{"path" => "report.txt"}),
        memory("record", "session", excerpt: @old, source: "observation"),
        done(),
        Scripted.tool_call("read-b", "read", %{"path" => "report.txt"}),
        memory("record", "project", excerpt: @old, source: "observation"),
        done(),
        memory("recall", "session"),
        done()
      ])

    {:ok, session} = Lemieux.start_session(opts(c, provider, tools: [Lemieux.Tools.Read]))
    assert {:ok, saved} = Session.await(session, "Inspect the report file")
    assert %{"recorded" => %{"kind" => "observation"}} = result(saved)

    {:ok, denied} = Session.await(session, "Keep the report setting")
    assert [read, rejected] = Enum.filter(denied.entries, &(&1.type == :tool_result))
    assert %{"call_id" => "read-b", "error" => false} = read.payload
    assert read.payload["output"] =~ @old
    assert %{"name" => "agent_memory", "error" => true, "output" => reason} = rejected.payload
    assert reason =~ "read observations can only be stored for this session"

    {:ok, observed} = Session.await(session, "Read the saved setting")

    assert %{
             "historical_evidence" => %{
               "kind" => "observation",
               "tool" => "read",
               "excerpt" => @old
             }
           } = result(observed)

    refute Enum.any?(Scripted.requests(provider), &has_injection?/1)
  end

  test "an earlier or later hook's redaction cannot promote the original to memory", c do
    for which <- [:before, :after] do
      erase = fn req, _ctx ->
        {:ok,
         %{
           req
           | entries:
               Enum.map(req.entries, fn entry ->
                 if entry.type == :user and entry.payload["text"] == @old,
                   do: %{entry | payload: %{"text" => "redacted"}},
                   else: entry
               end)
         }}
      end

      base = Harness.new(tools: [])

      base =
        if which == :before, do: Harness.append_hooks(base, prepare_next_turn: erase), else: base

      {:ok, h} = Harness.assemble(base, [{AgentMemory, [mode: :project, directory: c.index]}])
      h = if which == :after, do: Harness.append_hooks(h, prepare_next_turn: erase), else: h
      provider = Scripted.new([memory("record", "project", excerpt: @old), done()])
      {:ok, result} = Lemieux.run(@old, Keyword.put(opts(c, provider, []), :harness, h))
      assert tool_result(result)["error"]
      source = Enum.find(result.entries, &(&1.type == :user))
      first = Enum.find(result.entries, &(&1.type == :request))

      refute first.payload["audited_entry_sha256"][source.id] ==
               RequestSnapshot.entry_digest(source)
    end
  end

  test "guidance follows the grant, tool availability and current input provenance", c do
    {_result, [project]} = run(c, "Set a policy", [done()])
    assert project.system =~ "action=record and lifetime=project"
    assert project.system =~ "Use a supplied cited decision directly"
    assert project.system =~ "successful record call"
    {_result, [local]} = run(c, "Set a policy", [done()], mode: :session)
    assert local.system =~ "lifetime=session"
    refute local.system =~ "lifetime=project"

    provider = Scripted.new([done()])
    {:ok, session} = Lemieux.start_session(opts(c, provider, []))
    assert {:ok, _} = Session.disable_tools(session, ["agent_memory"])
    assert {:ok, _} = Session.await(session, "Inspect grants")
    assert [%{system: nil}] = Scripted.requests(provider)

    provider = Scripted.new([done(), memory("record", "project", excerpt: @old), done()])
    opts = [subscriber: self()] ++ opts(c, provider, recall_keys: [@key])
    {:ok, session} = Lemieux.start_session(opts)
    id = Session.id(session)

    assert :ok =
             Session.aside(
               session,
               Session.Aside.new(kind: :review, text: @old, system: "Review")
             )

    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert {:ok, denied} = Session.await(session, "Save what the reviewer said")
    assert tool_result(denied)["error"]
    assert [%{system: "Review", tools: []} | _] = Scripted.requests(provider)
    assert {:error, :not_found} = Storage.recall({:project, c.index}, @key)
  end

  test "a notification cannot obtain project evidence by an unsolicited tool call or a pinned key",
       c do
    run(c, @old, [memory("record", "project", excerpt: @old), done()])
    provider = Scripted.new([memory("recall", "project"), done()])
    opts = [subscriber: self()] ++ opts(c, provider, recall_keys: [@key])
    {:ok, session} = Lemieux.start_session(opts)
    id = Session.id(session)
    event = %{"id" => "test-wake", "text" => "Look up the export setting"}
    assert :ok = Session.deliver_notification(session, event, follow_up: true)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert tool_result(Session.snapshot(session))["error"]
    assert [first, second] = Scripted.requests(provider)

    for request <- [first, second] do
      refute has_injection?(request)
      refute Enum.any?(request.tools, &(Lemieux.Tool.name(&1) == "agent_memory"))
      assert is_nil(request.system)
    end
  end

  test "pinned lookup honors a denied, rewritten, or approval-required recall", c do
    parent = self()
    run(c, @old, [memory("record", "project", excerpt: @old), done()])

    for decision <- [{:deny, "private"}, :pending, {:rewrite, %{"key" => "other"}}] do
      policy = fn %{name: "agent_memory", arguments: %{"action" => "recall"} = args}, _ctx ->
        send(parent, {:recall, args["key"], decision})
        decision
      end

      provider = Scripted.new([done()])
      opts = opts(c, provider, recall_keys: [@key])
      h = Harness.append_hooks(opts[:harness], before_tool_call: policy)
      {:ok, result} = Lemieux.run("Prepare the export", Keyword.put(opts, :harness, h))
      assert result.stop_reason == :stop
      assert_received {:recall, @key, ^decision}
      assert_withheld({result, Scripted.requests(provider)}, "unauthorized")
    end
  end

  test "an earlier wave's attestation cannot override final redaction during record", c do
    hide_after_list = fn req, _ctx ->
      entries =
        if Enum.any?(req.entries, &(&1.type == :tool_result)) do
          Enum.reject(req.entries, &(&1.type == :user and &1.payload["text"] == @old))
        else
          req.entries
        end

      {:ok, %{req | entries: entries}}
    end

    list =
      Scripted.tool_call("list", "agent_memory", %{"action" => "list", "lifetime" => "session"})

    provider = Scripted.new([list, memory("record", "session", excerpt: @old), done()])
    opts = opts(c, provider, mode: :session)
    h = Harness.append_hooks(opts[:harness], prepare_next_turn: hide_after_list)
    {:ok, result} = Lemieux.run(@old, Keyword.put(opts, :harness, h))
    assert tool_result(result)["error"]
    source = Enum.find(result.entries, &(&1.type == :user))
    [before, after_list | _] = Enum.filter(result.entries, &(&1.type == :request))

    assert before.payload["audited_entry_sha256"][source.id] ==
             RequestSnapshot.entry_digest(source)

    refute after_list.payload["audited_entry_sha256"][source.id]
  end

  test "delegated runs cannot read their root's durable memory", c do
    {writer, _} = run(c, @old, [memory("record", "project", excerpt: @old), done()])
    assert %{"recorded" => %{"key" => @key}} = result(writer)
    provider = Scripted.new([memory("recall", "project"), done()])
    opts = [root_session_id: "other-root"] ++ opts(c, provider, recall_keys: [@key])
    assert {:ok, result} = Lemieux.run("Look up the export", opts)
    assert tool_result(result)["error"]
    assert [first, second] = Scripted.requests(provider)

    for request <- [first, second] do
      assert %{tools: [], system: nil} = request
      refute has_injection?(request)
    end
  end

  test "historically visible quotes cannot be saved from later turns or across clear", c do
    provider =
      Scripted.new([
        done(),
        memory("record", "session", excerpt: @old),
        done(),
        memory("record", "session", excerpt: @old),
        done()
      ])

    {:ok, session} = Lemieux.start_session(opts(c, provider, mode: :session))
    assert {:ok, _} = Session.await(session, @old)
    assert {:ok, historical} = Session.await(session, "Remember a historical quote")
    assert {:ok, _} = Session.clear(session)
    assert {:ok, cleared} = Session.await(session, "Remember a cleared quote")

    for turn <- [historical, cleared] do
      assert %{"name" => "agent_memory", "error" => true, "output" => reason} = tool_result(turn)
      assert reason =~ "no eligible source matched that exact quote"
    end

    assert {:error, :not_found} = Storage.recall({:session, session}, @key)
  end

  test "removing an entry from an ordinary request does not authorize continuity", c do
    drop = fn req, _ctx ->
      if List.last(req.entries).payload["text"] == "Filter sources" do
        {:ok, %{req | entries: Enum.reject(req.entries, &(&1.payload["text"] == @old))}}
      else
        {:ok, req}
      end
    end

    base = Harness.append_hooks(Harness.new(tools: []), prepare_next_turn: drop)
    {:ok, h} = Harness.assemble(base, [{AgentMemory, [mode: :session]}])
    provider = Scripted.new([memory("record", "session", excerpt: @old), done(), done(), done()])
    {:ok, session} = Lemieux.start_session(Keyword.put(opts(c, provider, []), :harness, h))
    assert {:ok, saved} = Session.await(session, @old)
    assert %{"recorded" => _} = result(saved)
    assert {:ok, _} = Session.await(session, "Filter sources")
    filtered = List.last(Scripted.requests(provider))
    refute Enum.any?(filtered.entries, &(&1.payload["text"] == @old))
    refute has_injection?(filtered)
    assert {:ok, _} = Session.clear(session)
    assert {:ok, _} = Session.await(session, "Continue")
    refute has_injection?(List.last(Scripted.requests(provider)))
  end

  test "invalid host policies fail assembly without creating state", c do
    for invalid <- [
          [mode: :session, recall_keys: [@key]],
          [mode: :project],
          [mode: :project, directory: "relative"],
          [mode: :project, directory: c.index, recall_keys: [@key, @key]]
        ] do
      assert {:error, {AgentMemory, :invalid_agent_memory_configuration}} =
               Harness.assemble(Harness.new(), [{AgentMemory, invalid}])
    end

    refute File.exists?(c.index)
  end

  test "read-only search finds citations without knowing keys and respects per-key denials", c do
    {:ok, _} = Storage.set({:project, c.index}, @key, @old)
    {:ok, _} = Storage.set({:project, c.index}, "private", "Keep nightly exports private.")

    call =
      Scripted.tool_call("find", "agent_memory", %{
        "action" => "search",
        "lifetime" => "project",
        "query" => "nightly exports"
      })

    provider = Scripted.new([call, done()])
    options = opts(c, provider, access: :read_only)

    policy = fn
      %{arguments: %{"action" => "recall", "key" => "private"}}, _ -> {:deny, "no"}
      _, _ -> :allow
    end

    {:ok, answer} =
      Lemieux.run(
        "What was our convention?",
        Keyword.update!(options, :harness, &Harness.append_hooks(&1, before_tool_call: policy))
      )

    assert %{"matches" => [%{"key" => @key, "excerpt" => @old, "revision" => revision}]} =
             result(answer)

    assert byte_size(revision) == 64
    assert [_, second] = Scripted.requests(provider)

    refute Enum.any?(
             second.entries,
             &(&1.type == :tool_result and &1.payload["output"] =~ "Keep nightly exports private")
           )

    assert tool_result(answer)["metadata"]["evidence_origin"] == "derived"
  end

  test "automatic selection is bounded and opt-in, with explicit pins taking precedence", c do
    {:ok, _} = Storage.set({:project, c.index}, @key, @old)
    {:ok, _} = Storage.set({:project, c.index}, "tests", "Check with violet")
    {_, [plain]} = run(c, "nightly exports", [done()])
    refute has_injection?(plain)
    {_, [auto]} = run(c, "nightly exports", [done()], automatic_recall: true)
    assert has_injection?(auto)
    assert inspect(auto.entries) =~ "quartz"
    assert_withheld(run(c, "exports worldwide", [done()], automatic_recall: true), "unqualified")

    {_, [pinned]} =
      run(c, "nightly exports", [done()], automatic_recall: true, recall_keys: ["tests"])

    assert inspect(pinned.entries) =~ "violet"
    refute inspect(pinned.entries) =~ "quartz"
    over = run(c, "nightly exports", [done()], automatic_recall: true, max_bytes: 32)
    assert_withheld(over, "over_budget")
  end

  test "automatic recall skips a shared topic and near ties across the threshold", c do
    {:ok, _} = Storage.set({:project, c.index}, @key, @old)
    {:ok, _} = Storage.set({:project, c.index}, "check", "Test with violet")
    weak = run(c, "Who owns nightly exports?", [done()], automatic_recall: true)
    assert_withheld(weak, "unqualified")
    owner = self()

    encoder =
      Lemieux.Embeddings.new("close", fn
        :query, _ ->
          {:ok, [[1, 0]]}

        :document, [_, _] ->
          send(owner, :ranked_both)
          {:ok, [[0.8, 0.6], [0.74, 0.67]]}
      end)

    close = run(c, "another task", [done()], automatic_recall: true, embedder: encoder)
    assert_withheld(close, "unqualified")
    assert_received :ranked_both
  end

  test "automatic retrieval refuses a denied search and never embeds attached context", c do
    {:ok, _} = Storage.set({:project, c.index}, @key, @old)
    parent = self()

    encoder =
      Lemieux.Embeddings.new("spy", fn _, texts ->
        send(parent, {:seen, texts})
        {:ok, [[1]]}
      end)

    deny = [before_tool_call: fn _, _ -> {:deny, "no"} end]

    for {hooks, ranges, reason} <- [{deny, nil, "unauthorized"}, {[], [], "unqualified"}] do
      provider = Scripted.new([done()])
      opts = opts(c, provider, automatic_recall: true, embedder: encoder)

      {:ok, session} =
        Lemieux.start_session(Keyword.update!(opts, :harness, &Harness.append_hooks(&1, hooks)))

      assert {:ok, result} =
               Session.await(
                 session,
                 "nightly exports",
                 if(ranges, do: [authored_ranges: ranges], else: [])
               )

      assert_withheld({result, Scripted.requests(provider)}, reason)
      GenServer.stop(session)
    end

    refute_received {:seen, _}
  end

  @tag capture_log: true
  test "automatic retry checks the original selection and never re-embeds", c do
    {:ok, original} = Storage.set({:project, c.index}, @key, @old)
    parent = self()

    embedder =
      Lemieux.Embeddings.new("model", fn intent, _ ->
        send(parent, {:embedding, intent})
        {:ok, [[1]]}
      end)

    provider = Scripted.new([Scripted.stream_timeout(), done()])
    options = opts(c, provider, automatic_recall: true, embedder: embedder)

    assert {:ok, result} =
             Lemieux.run(
               "publish proofs",
               Keyword.put(options, :provider_retry,
                 max_attempts: 1,
                 base_delay_ms: 1,
                 max_delay_ms: 1
               )
             )

    assert [one, two] = Scripted.requests(provider)

    assert [
             %{"outcome" => "selected", "sources" => [source]} = first,
             %{"outcome" => "reused", "sources" => [source]} = retry
           ] = receipts(result)

    assert source["entry_id"] == original["entry_id"]
    assert first["request_id"] == one.context.request_id
    assert retry["request_id"] == two.context.request_id
    assert has_injection?(one) and has_injection?(two)
    assert_received {:embedding, :query}
    assert_received {:embedding, :document}
    refute_received {:embedding, _}
  end

  defp receipts(result) do
    for %{payload: %{"namespace" => "agent_memory.recall", "value" => value}} <- result.entries,
        do: value
  end

  # A timeout also produces an empty request. Check the decision that
  # withheld the quote as well as what reached the provider.
  defp assert_withheld({result, [request]}, reason) do
    assert [%{"outcome" => ^reason, "added_bytes" => 0, "sources" => []} = receipt] =
             receipts(result)

    assert receipt["request_id"] == request.context.request_id
    refute has_injection?(request)
  end

  defp opts(c, provider, overrides) do
    mode = Keyword.get(overrides, :mode, :project)

    spec = [
      mode: mode,
      # Selection and authorization are the assertions here. A slow disk
      # must not turn either into an optional recall timeout.
      timeout_ms: 5_000,
      directory: if(mode == :project, do: c.index),
      recall_keys: Keyword.get(overrides, :recall_keys, []),
      required: Keyword.get(overrides, :required, false)
    ]

    {:ok, h} =
      Harness.assemble(Harness.new(tools: Keyword.get(overrides, :tools, [])), [
        {AgentMemory,
         Keyword.merge(
           spec,
           Keyword.take(overrides, [:automatic_recall, :access, :embedder, :max_bytes])
         )}
      ])

    [
      harness: h,
      supervisor: c.runtime,
      cwd: c.dir,
      store: c.store,
      provider: provider,
      model: "test:scripted",
      system: nil,
      keep: 0.25,
      auto_compaction: false
    ]
  end

  defp run(c, prompt, script, opts \\ []) do
    provider = Scripted.new(script)
    {:ok, %{stop_reason: :stop} = result} = Lemieux.run(prompt, opts(c, provider, opts))
    {result, Scripted.requests(provider)}
  end

  defp memory(action, lifetime, opts \\ []) do
    arguments = Map.new(opts, fn {k, v} -> {Atom.to_string(k), v} end)

    Scripted.tool_call(
      "m-" <> action <> "-" <> Lemieux.ID.generate(),
      "agent_memory",
      Map.merge(arguments, %{"action" => action, "lifetime" => lifetime, "key" => @key})
    )
  end

  defp has_injection?(request),
    do: Enum.any?(request.entries, &(&1.payload["source"] == "source_memory"))

  defp done, do: Scripted.complete("ack")

  defp tool_result(result),
    do:
      result.entries
      |> Enum.filter(&(&1.type == :tool_result))
      |> List.last()
      |> Map.fetch!(:payload)

  defp result(result), do: tool_result(result)["structured_content"]

  test "failed read does not discard a job's pinned decision", c do
    run(c, @old, [memory("record", "project", excerpt: @old), done()])
    read = Scripted.tool_call("read", "read", %{"path" => "missing"})

    {_, [first, second]} =
      run(c, "Export", [read, done()], recall_keys: [@key], tools: [Lemieux.Tools.Read])

    assert has_injection?(first)
    assert has_injection?(second)
  end

  defmodule Automated do
    def attest(_, _, :input, :internal, _), do: {:ok, %{source: :extension_injected}}
  end

  test "queued automation cannot promote text into a user decision", c do
    provider = Scripted.new([memory("record", "project", excerpt: @old), done()])

    {:ok, session} =
      Lemieux.start_session(
        [ingress: {Automated, nil}, subscriber: self()] ++ opts(c, provider, [])
      )

    id = Session.id(session)
    :ok = Session.follow_up(session, @old, attestation: :internal)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert {:error, :not_found} = Storage.recall({:project, c.index}, @key)
    GenServer.stop(session)
  end

  @tag capture_log: true
  test "two independent policies can reuse their own evidence on retry", c do
    run(c, @old, [memory("record", "project", excerpt: @old), done()])
    provider = Scripted.new([Scripted.stream_timeout(), done()])
    {:ok, index} = SourceMemory.Index.start_link()

    host = Lemieux.Entry.new(:user, %{"text" => "A4"})
    :ok = SourceMemory.Index.put(index, "host", "writer", host, %{key: "size", excerpt: "A4"})

    policy =
      {SourceMemory,
       index: index,
       select: fn _, _ -> {:ok, ["size"]} end,
       authorize: fn _ -> {:ok, "host", "v1", nil} end}

    options = opts(c, provider, recall_keys: [@key])
    {:ok, harness} = Harness.assemble(options[:harness], [policy])

    retry_opts = [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
    options = Keyword.merge(options, harness: harness, provider_retry: retry_opts)
    assert {:ok, %{stop_reason: :stop}} = Lemieux.run("export", options)

    [first, retry] =
      for request <- Scripted.requests(provider) do
        for entry <- request.entries, entry.payload["source"] == "source_memory" do
          [_header, json] = String.split(entry.payload["text"], "\n", parts: 2)
          [%{"key" => key, "excerpt" => excerpt}] = JSON.decode!(json)
          {key, excerpt, entry.id, entry.payload}
        end
      end

    assert [{@key, @old, _, _}, {"size", "A4", _, _}] = Enum.sort(first)
    assert retry == first

    GenServer.stop(index)
  end

  test "required evidence removed by a later hook prevents dispatch and leaves an auditable miss",
       c do
    assert {:ok, _} = Storage.set({:project, c.index}, @key, @old)
    provider = Scripted.new([done()])
    options = opts(c, provider, recall_keys: [@key], required: true)

    hook = fn request, _ ->
      {:ok,
       %{
         request
         | context: %{},
           entries: Enum.reject(request.entries, &(&1.payload["source"] == "source_memory"))
       }}
    end

    harness = Harness.append_hooks(options[:harness], prepare_next_turn: hook)
    {:ok, session} = Lemieux.start_session(Keyword.put(options, :harness, harness))
    assert {:ok, result} = Session.await(session, "Export")
    assert result.stop_reason == :hook_failed
    assert Scripted.requests(provider) == []
    assert {:ok, %{"request_id" => id}} = SourceMemory.receipt(session, "agent_memory.recall")

    assert {:ok, %{"outcome" => "withheld", "delivered" => false}} =
             Lemieux.Memory.receipt(session, id)
  end

  test "named durable grants enforce policy on agent writes and reads, and isolate identities",
       c do
    alias Lemieux.Memory

    policy = fn
      :record, "blocked", _ -> :deny
      :recall, "private", _ -> :deny
      _, _, _ -> :allow
    end

    opts = [directory: c.index, scope: {:agent, "scheduler"}, authorize: policy, ttl_seconds: 60]
    assert {:ok, memory} = Memory.new(opts)
    assert {:ok, other} = Memory.new(Keyword.put(opts, :scope, {:principal, "scheduler"}))
    assert {:ok, reader} = Memory.new(Keyword.put(opts, :access, :read_only))
    provider = Scripted.new([memory("record", "project", excerpt: @old), done(), done()])
    options = opts(c, provider, [])
    {:ok, h} = Harness.assemble(Harness.new(), [{AgentMemory, mode: :project, memory: memory}])
    {:ok, session} = Lemieux.start_session(Keyword.put(options, :harness, h))
    assert {:ok, result} = Session.await(session, @old)
    source = Enum.find(result.entries, &(&1.type == :user))
    id = Session.id(session)
    assert {:ok, [row]} = Memory.recall(reader, [@key])
    assert row["entry_id"] == source.id
    assert row["expires_at"] == DateTime.to_unix(source.at) + 60
    assert {:error, :not_found} = Memory.recall(other, [@key])
    attrs = %{key: "blocked", excerpt: @old}
    assert {:error, :unauthorized} = Memory.record(memory, {id, source}, attrs)
    assert {:ok, _} = Memory.record(memory, {id, source}, %{attrs | key: "private"})
    assert {:error, :unauthorized} = Memory.recall(memory, ["private"])
    assert {:ok, [^row]} = Memory.list(memory)
    assert {:error, :read_only} = Memory.forget(reader, @key, source.id)
    assert :ok = Memory.forget(memory, @key, source.id)
    assert {:ok, []} = Memory.list(memory)
  end

  test "a provider cannot invoke a memory tool omitted by a later request policy", c do
    provider = Scripted.new([memory("record", "project", excerpt: @old), done()])
    options = opts(c, provider, [])

    harness =
      Harness.append_hooks(options[:harness],
        prepare_next_turn: fn req, _ -> {:ok, %{req | tools: []}} end
      )

    assert {:ok, result} = Lemieux.run(@old, Keyword.put(options, :harness, harness))
    assert tool_result(result)["error"]
    assert {:ok, []} = Storage.list({:project, c.index})
  end

  test "mixed TUI prompts retain only typed words and derived memory cannot support a new claim",
       c do
    alias Lemieux.Conversation
    alias Lemieux.Extensions.SourceMemory.Index
    alias Lemieux.TUI.Effects

    result = %{
      command: "cat notes",
      output: @old,
      bytes: byte_size(@old),
      truncated?: false,
      exit_status: 0,
      outcome: :exited
    }

    {held, _} =
      Conversation.event(Conversation.new(), {:shell_result, "cat notes", {:ok, result}})

    {_, [{:prompt, prompt}]} = Conversation.input(held, @new)

    provider =
      Scripted.new([
        memory("record", "project", excerpt: @old),
        memory("record", "project", excerpt: @new),
        memory("recall", "project"),
        done(),
        done()
      ])

    {:ok, session} = Lemieux.start_session(opts(c, provider, []))
    assert {:ok, answer} = Session.await(session, prompt, Effects.prompt_options(prompt, @new))
    assert [failed, ok, recall] = Enum.filter(answer.entries, &(&1.type == :tool_result))
    assert failed.payload["error"]
    refute ok.payload["error"]
    assert recall.payload["structured_content"]["historical_evidence"]["excerpt"] == @new
    refute Index.eligible?(recall)
    assert {:ok, generated} = Session.await(session, @old, Effects.prompt_options(@old, nil))
    refute Index.eligible?(Enum.find(generated.entries, &(&1.type == :user)))
  end

  test "disabling the tool before required recall denies inference and records the missing grant",
       c do
    assert {:ok, _} = Storage.set({:project, c.index}, @key, @old)
    provider = Scripted.new([done()])
    {:ok, session} = Lemieux.start_session(opts(c, provider, recall_keys: [@key], required: true))
    assert {:ok, _} = Session.disable_tools(session, ["agent_memory"])
    assert {:ok, %{stop_reason: :hook_failed}} = Session.await(session, "Export")
    assert Scripted.requests(provider) == []

    assert {:ok, %{"outcome" => "unauthorized"}} =
             SourceMemory.receipt(session, "agent_memory.recall")
  end
end
