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

  @moduletag :tmp_dir
  @old "Prepare nightly exports with quartz."
  @new "Prepare nightly exports with amber."
  @key "export.format"

  setup %{tmp_dir: dir} do
    runtime = :"agent_mem_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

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

    receipt =
      Enum.find(qualified.entries, &(&1.payload["namespace"] == "source_memory")).payload["value"]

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

  test "a session quote survives compaction and resume, but neither fresh nor forked sessions inherit it",
       c do
    provider =
      Scripted.new(
        [memory("record", "session", excerpt: @old), done()] ++ List.duplicate(done(), 10)
      )

    {:ok, session} = Lemieux.start_session(opts(c, provider, mode: :session))
    {:ok, writer} = Session.await(session, @old)
    id = result(writer)["recorded"]["entry_id"]
    assert is_binary(id)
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

    session_id = Session.id(session)
    GenServer.stop(session)

    {:ok, fork} = Transcript.fork(c.store, session_id)

    for {origin, should_read?} <- [{session_id, true}, {fork, false}] do
      provider = Scripted.new([memory("recall", "session"), done()])

      {:ok, resumed} =
        Lemieux.resume_session([resume: origin] ++ opts(c, provider, mode: :session))

      {:ok, outcome} = Session.await(resumed, "Restore setting")
      assert result(outcome) != nil == should_read?
      GenServer.stop(resumed)
    end

    {fresh, _} = run(c, "Restore", [memory("recall", "session"), done()], mode: :session)
    assert tool_result(fresh)["error"]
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
    read = Scripted.tool_call("read-a", "read", %{"path" => "report.txt"})

    provider =
      Scripted.new([
        read,
        memory("record", "session", excerpt: @old, source: "observation"),
        done(),
        memory("record", "project", excerpt: @old, source: "observation"),
        done(),
        memory("recall", "session"),
        done()
      ])

    {:ok, session} = Lemieux.start_session(opts(c, provider, tools: [Lemieux.Tools.Read]))
    assert {:ok, saved} = Session.await(session, "Inspect the report file")
    assert %{"recorded" => %{"kind" => "observation"}} = result(saved)
    {:ok, denied} = Session.await(session, "Keep the report setting")
    assert tool_result(denied)["error"]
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

    for request <- Scripted.requests(provider) do
      refute has_injection?(request)
      refute Enum.any?(request.tools, &(Lemieux.Tool.name(&1) == "agent_memory"))
      refute (request.system || "") =~ "session memory"
    end
  end

  test "automatic lookup honors a denied, rewritten, or approval-required recall", c do
    run(c, @old, [memory("record", "project", excerpt: @old), done()])

    for decision <- [{:deny, "private"}, :pending, {:rewrite, %{"key" => "other"}}] do
      policy = fn %{name: "agent_memory", arguments: %{"action" => "recall"}}, _ctx ->
        decision
      end

      provider = Scripted.new([done()])
      opts = opts(c, provider, recall_keys: [@key])
      h = Harness.append_hooks(opts[:harness], before_tool_call: policy)
      {:ok, result} = Lemieux.run("Prepare the export", Keyword.put(opts, :harness, h))
      assert result.stop_reason == :stop
      assert [request] = Scripted.requests(provider)
      refute has_injection?(request)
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
    run(c, @old, [memory("record", "project", excerpt: @old), done()])
    provider = Scripted.new([memory("recall", "project"), done()])
    opts = [root_session_id: "other-root"] ++ opts(c, provider, recall_keys: [@key])
    assert {:ok, result} = Lemieux.run("Look up the export", opts)
    assert tool_result(result)["error"]
    assert Enum.all?(Scripted.requests(provider), &(&1.tools == [] and is_nil(&1.system)))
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
    assert {:ok, result} = Session.await(session, "Remember a historical quote")
    assert tool_result(result)["error"]
    assert {:ok, _} = Session.clear(session)
    assert {:ok, result} = Session.await(session, "Remember a cleared quote")
    assert tool_result(result)["error"]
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

  defp opts(c, provider, overrides) do
    mode = Keyword.get(overrides, :mode, :project)

    spec = [
      mode: mode,
      directory: if(mode == :project, do: c.index),
      recall_keys: Keyword.get(overrides, :recall_keys, [])
    ]

    {:ok, h} =
      Harness.assemble(Harness.new(tools: Keyword.get(overrides, :tools, [])), [
        {AgentMemory, spec}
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
end
