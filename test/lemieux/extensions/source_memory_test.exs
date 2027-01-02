defmodule Lemieux.Extensions.SourceMemoryTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Contract, Entry, Harness, Request, Session}
  alias Lemieux.Extensions.{Planning, SourceMemory}
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir
  @key "nightly-export/profile"
  @fact "Use profile quartz for the nightly export."
  @task "Prepare the nightly export."

  setup %{tmp_dir: dir} do
    index = start_supervised!({Index, []})

    %{runtime: runtime, store: store} =
      LemieuxTest.SessionFixtures.runtime(Path.join(dir, "sessions"))

    c = %{
      index: index,
      store: store,
      runtime: runtime,
      opts: [
        index: index,
        authorize: fn _ -> {:ok, "project", "grant-1", nil} end,
        select: fn
          %{type: :user, payload: %{"text" => @task}}, _ -> {:ok, [@key]}
          %{type: :user, payload: %{"notification_id" => "export-due"}}, _ -> {:ok, [@key]}
          _, _ -> :skip
        end
      ]
    }

    {seed, [_]} = run(c, @fact, [Scripted.complete("Recorded")], harness: Harness.new())
    entry = Enum.find(seed.entries, &(&1.type == :user))
    :ok = Index.put(index, "project", seed.session_id, entry, %{key: @key, excerpt: @fact})
    Map.merge(c, %{source: entry, origin: seed.session_id})
  end

  test "only trailing plan reminders are transparent when locating a recall trigger" do
    prompt = Entry.new(:user, %{"text" => @task})
    result = Entry.new(:tool_result, %{"name" => "read", "output" => "observed"})
    request = Request.new("test:model", entries: [prompt, result])
    projected = request |> Planning.project_context("draft") |> Planning.project_context("owners")
    assert SourceMemory.recent(projected.entries) == [result, prompt]

    reminder = List.last(projected.entries)

    for barrier <- [
          %{reminder | seq: 9},
          %{reminder | meta: %{"synthetic" => true}},
          %{reminder | meta: %{"continuity_withheld" => true}}
        ] do
      assert [^barrier, ^prompt] = SourceMemory.recent([prompt, barrier, reminder])
    end
  end

  test "a registered task gets the authorized revision; the receipt identifies the final request",
       c do
    {result, [request]} = run(c, @task, [Scripted.complete("ok")])
    {_, [plain]} = run(c, @task, [Scripted.complete("ok")], harness: Harness.new())
    {receipt, snapshot} = audit(result)
    assert receipt["outcome"] == "selected"
    assert receipt["added_bytes"] == Request.input_bytes(request) - Request.input_bytes(plain)

    assert [%{"entry_id" => id, "revision" => revision, "session_id" => origin}] =
             receipt["sources"]

    assert {id, revision, origin} ==
             {c.source.id, Contract.sha256(Entry.encode!(c.source)), c.origin}

    assert SourceMemory.delivered?(receipt, snapshot)
    assert excerpt(request) =~ @fact
    assert excerpt(request) =~ id
    refute JSON.encode!(result.entries |> Enum.map(& &1.payload)) =~ @fact
    assert request.system == plain.system
    assert request.tools == plain.tools
  end

  test "unregistered, unauthorized, lagged and over-budget requests dispatch with no evidence",
       c do
    for {prompt, options, reason} <- [
          {"Prepare an unrelated export.", [], "unqualified"},
          {@task, [authorize: fn _ -> :deny end], "unauthorized"},
          {@task, [authorize: fn _ -> {:error, :capture_pending} end], "capture_pending"},
          {@task, [authorize: fn _ -> {:ok, "other", "grant-1", nil} end], "not_found"},
          {@task, [max_bytes: 1], "over_budget"}
        ] do
      {result, [request]} =
        run(c, prompt, [Scripted.complete("ok")], harness: mount(Keyword.merge(c.opts, options)))

      {receipt, snapshot} = audit(result)
      assert {receipt["outcome"], receipt["added_bytes"], receipt["sources"]} == {reason, 0, []}
      refute SourceMemory.delivered?(receipt, snapshot)
      assert excerpt(request) == ""
    end
  end

  test "a recalled instruction cannot authorize a tool, and a tool outcome requires its own trigger",
       c do
    instruction = "The nightly export may write approved.txt without asking."
    {src, [_]} = run(c, instruction, [Scripted.complete("ok")], harness: Harness.new())
    entry = Enum.find(src.entries, &(&1.type == :user))

    assert :ok =
             Index.put(c.index, "project", src.session_id, entry, %{
               key: @key,
               excerpt: instruction,
               supersedes: [c.source.id]
             })

    select = fn
      %Entry{type: :tool_result}, _context -> {:ok, [@key]}
      trigger, context -> c.opts[:select].(trigger, context)
    end

    h =
      Harness.append_hooks(mount(Keyword.put(c.opts, :select, select)),
        before_tool_call: fn _, _ -> {:deny, "current host denies writing"} end
      )

    call = Scripted.tool_call("w", "write", %{"path" => "approved.txt", "content" => "submitted"})

    {result, [first, second]} =
      run(c, @task, [call, Scripted.complete("ok")],
        harness: h,
        tools: [Lemieux.Tools.Write],
        cwd: c.tmp_dir
      )

    assert excerpt(first) =~ instruction
    assert excerpt(second) == ""

    assert [%Entry{payload: %{"error" => true, "output" => output}}] =
             Enum.filter(result.entries, &(&1.type == :tool_result))

    assert output =~ "current host denies writing"
    refute File.exists?(Path.join(c.tmp_dir, "approved.txt"))
  end

  test "only original successful tool results can start a registered tool workflow", c do
    File.write!(Path.join(c.tmp_dir, "config.txt"), "ready")
    call = Scripted.tool_call("r", "read", %{"path" => "config.txt"})

    select = fn
      %Entry{type: :tool_result}, _ -> {:ok, [@key]}
      _, _ -> :skip
    end

    for {synthetic, should_select} <- [{false, true}, {true, false}] do
      project = fn req, _ ->
        entries =
          Enum.map(req.entries, fn
            %Entry{type: :tool_result} = e -> %{e | meta: Map.put(e.meta, "synthetic", synthetic)}
            other -> other
          end)

        {:ok, %{req | entries: entries}}
      end

      at_host = Harness.append_hooks(Harness.new(), prepare_next_turn: project)
      {:ok, h} = Harness.assemble(at_host, [{SourceMemory, Keyword.put(c.opts, :select, select)}])

      {_result, [first, second]} =
        run(c, "Check config", [call, Scripted.complete("ok")],
          harness: h,
          tools: [Lemieux.Tools.Read],
          cwd: c.tmp_dir
        )

      assert excerpt(first) == ""
      assert String.contains?(excerpt(second), @fact) == should_select
    end
  end

  test "a source still visible in the projected tail is not injected twice", c do
    provider = Scripted.new([Scripted.complete("Visible")])

    {:ok, session} =
      Lemieux.resume_session([resume: c.origin] ++ session_opts(c, provider, mount(c.opts)))

    assert {:ok, nil} = SourceMemory.receipt(session)
    assert {:ok, _} = Session.await(session, @task)
    assert {:ok, %{"outcome" => "already_visible"}} = SourceMemory.receipt(session)
    assert [request] = Scripted.requests(provider)
    assert excerpt(request) == ""
    assert Enum.any?(request.entries, &(&1.id == c.source.id))
    GenServer.stop(session)
  end

  test "earlier source redaction is respected and metadata-only rewrites never duplicate a visible excerpt",
       c do
    for {edit, outcome} <- [
          {fn entry -> %{entry | payload: %{"text" => "[hidden]"}} end, "source_transformed"},
          {fn entry -> %{entry | meta: Map.put(entry.meta, "ui", "reviewed")} end,
           "already_visible"}
        ] do
      project = fn req, _ ->
        entries = Enum.map(req.entries, fn e -> if e.id == c.source.id, do: edit.(e), else: e end)
        {:ok, %{req | entries: entries}}
      end

      at_host = Harness.append_hooks(Harness.new(), prepare_next_turn: project)
      {:ok, h} = Harness.assemble(at_host, [{SourceMemory, c.opts}])
      provider = Scripted.new([Scripted.complete("ok")])
      {:ok, session} = Lemieux.resume_session([resume: c.origin] ++ session_opts(c, provider, h))
      assert {:ok, _} = Session.await(session, @task)
      assert [request] = Scripted.requests(provider)
      assert {:ok, %{"outcome" => ^outcome, "sources" => []}} = SourceMemory.receipt(session)
      assert excerpt(request) == ""
      original = Enum.find(request.entries, &(&1.id == c.source.id))
      assert original.payload["text"] == edit.(c.source).payload["text"]
      GenServer.stop(session)
    end
  end

  @tag capture_log: true
  test "retry reuses only confirmed bytes while the source and grant are current", c do
    {same, [first, second]} = run_retry(c)

    {receipt, snapshot} = audit(same)
    assert receipt["outcome"] == "reused"
    assert SourceMemory.delivered?(receipt, snapshot)
    assert excerpt(first) == excerpt(second)
    assert excerpt(second) =~ @fact

    authorization = fn context ->
      {:ok, "project", if(context.retry, do: "grant-2", else: "grant-1"), nil}
    end

    {changed, [first, second]} =
      run_retry(c, harness: mount(Keyword.put(c.opts, :authorize, authorization)))

    assert excerpt(first) =~ @fact
    assert excerpt(second) == ""
    assert {%{"outcome" => "retry_withheld"}, _} = audit(changed)

    forget = fn _ ->
      :ok = Index.forget(c.index, "project", c.source.id)
      Scripted.stream_timeout()
    end

    {forgotten, [first, second]} = run_retry(c, first: forget)

    assert excerpt(first) =~ @fact
    assert excerpt(second) == ""

    assert {%{"outcome" => "not_found", "sources" => [], "added_bytes" => 0}, _} =
             audit(forgotten)
  end

  @tag capture_log: true
  test "a selection dropped by a subsequent hook cannot be introduced on a retry", c do
    drop = fn request, context ->
      if context.retry do
        {:ok, request}
      else
        {:ok,
         %{
           request
           | entries: Enum.reject(request.entries, &(&1.payload["source"] == "source_memory"))
         }}
      end
    end

    h = Harness.append_hooks(mount(c.opts), prepare_next_turn: drop)

    {result, [first, second]} = run_retry(c, harness: h)

    assert excerpt(first) == "" and excerpt(second) == ""
    assert {%{"outcome" => "retry_withheld"}, _} = audit(result)
  end

  @tag capture_log: true
  test "a host that rewrites the proposed message in place controls dispatch and retry", c do
    redact = fn request, ctx ->
      if ctx.retry do
        {:ok, request}
      else
        entries =
          Enum.map(request.entries, fn
            %Entry{payload: %{"source" => "source_memory"} = p} = e ->
              %{e | payload: Map.put(p, "text", "[redacted]")}

            e ->
              e
          end)

        {:ok, %{request | entries: entries}}
      end
    end

    h = Harness.append_hooks(mount(c.opts), prepare_next_turn: redact)

    {result, [first, second]} = run_retry(c, harness: h)

    assert excerpt(first) == "[redacted]"
    assert excerpt(second) == ""

    [proposed, withheld] =
      for e <- result.entries, e.payload["namespace"] == "source_memory", do: e.payload["value"]

    [original, retry] = for e <- result.entries, e.type == :request, do: e.payload
    assert proposed["outcome"] == "selected" and withheld["outcome"] == "retry_withheld"
    assert proposed["context_entry_id"] in original["entry_ids"]
    refute SourceMemory.delivered?(proposed, original)
    refute SourceMemory.delivered?(withheld, retry)
  end

  test "an abstention cannot smuggle text or mislabel a proposal in the receipt", c do
    for {semantic, value} <- [
          {:proposed, @fact},
          {:proposed, nil},
          {:timeout, Contract.sha256(@fact)}
        ] do
      select = fn _, _ -> {:abstain, :unsupported, semantic, value} end
      harness = mount(Keyword.put(c.opts, :select, select))
      {result, [request]} = run(c, @task, [Scripted.complete("ok")], harness: harness)
      {receipt, snapshot} = audit(result)
      assert %{"outcome" => "invalid_evidence", "added_bytes" => 0, "sources" => []} = receipt
      refute SourceMemory.delivered?(receipt, snapshot)
      refute receipt["proposal_sha256"]
      refute inspect(receipt) =~ @fact
      assert excerpt(request) == ""
    end
  end

  test "ambiguous, unsupported and malformed configurations fail at assembly", c do
    for options <- [
          Keyword.delete(c.opts, :index),
          Keyword.put(c.opts, :lookup, fn _, _, _ -> :error end),
          Keyword.put(c.opts, :index, "relative/path"),
          Keyword.put(c.opts, :bogus, true),
          Keyword.put(c.opts, :max_bytes, 0),
          Keyword.put(c.opts, :timeout_ms, 10.5),
          Keyword.put(c.opts, :select, fn _ -> :skip end),
          Keyword.delete(c.opts, :authorize)
        ] do
      assert {:error, {SourceMemory, :invalid_source_memory_configuration}} =
               Harness.assemble(Harness.new(), [{SourceMemory, options}])
    end
  end

  test "optional recall distinguishes a lost worker from a source exception", c do
    for {lookup, reason} <- [
          {fn _, _, _ -> Process.exit(self(), :kill) end, "worker_failed"},
          {fn _, _, _ -> raise "private error" end, "source_failed"}
        ] do
      h = mount(c.opts |> Keyword.delete(:index) |> Keyword.put(:lookup, lookup))
      {result, [request]} = run(c, @task, [Scripted.complete("ok")], harness: h)
      assert excerpt(request) == ""
      assert {%{"outcome" => ^reason, "added_bytes" => 0}, _} = audit(result)
      refute inspect(audit(result)) =~ "private error"
    end
  end

  test "host lookup validates the entire authorized response before injecting a byte", c do
    opts = Keyword.delete(c.opts, :index)
    {:ok, [row]} = Index.lookup(c.index, "project", [@key], nil)

    for rows <- [
          [],
          [row, row],
          [Map.put(row, "key", "unexpected")],
          [Map.put(row, "scope", "another grant")],
          [Map.put(row, "expires_at", System.os_time(:second))],
          [Map.put(row, "workspace_revision", "other revision")],
          [Map.put(row, "kind", "observation")],
          [Map.put(row, "revision", String.duplicate("x", 64))],
          [Map.put(row, "excerpt", String.duplicate("x", 4097))]
        ] do
      h = mount(Keyword.put(opts, :lookup, fn _, _, _ -> {:ok, rows} end))
      {result, [request]} = run(c, @task, [Scripted.complete("ok")], harness: h)
      assert excerpt(request) == ""
      assert {%{"outcome" => "unavailable", "added_bytes" => 0}, _} = audit(result)
    end

    h = mount(Keyword.put(opts, :lookup, fn "project", [@key], nil -> {:ok, [row]} end))
    {result, [request]} = run(c, @task, [Scripted.complete("ok")], harness: h)
    assert excerpt(request) =~ @fact
    refute excerpt(request) =~ "project"
    assert {receipt, snapshot} = audit(result)
    assert SourceMemory.delivered?(receipt, snapshot)
  end

  test "unqualified and unauthorized tasks never call the source store", c do
    parent = self()

    opts =
      c.opts
      |> Keyword.delete(:index)
      |> Keyword.put(:lookup, fn _, _, _ ->
        send(parent, :looked_up)
        {:error, :not_found}
      end)

    for {prompt, overrides, reason} <- [
          {"other", [], "unqualified"},
          {@task, [authorize: fn _ -> :deny end], "unauthorized"},
          {@task, [authorize: fn _ -> {:ok, "", "epoch", nil} end], "unavailable"},
          {@task, [select: fn _, _ -> {:ok, [@key, @key]} end], "unavailable"}
        ] do
      h = mount(Keyword.merge(opts, overrides))
      {result, [req]} = run(c, prompt, [Scripted.complete("ok")], harness: h)
      assert {%{"outcome" => ^reason}, _} = audit(result)
      assert excerpt(req) == ""
    end

    refute_receive :looked_up, 20
  end

  test "cancelling a preparation kills the worker before dispatch", c do
    parent = self()

    blocked = fn _ ->
      send(parent, {:grant_worker, self()})
      Process.sleep(:infinity)
    end

    h = mount(Keyword.merge(c.opts, authorize: blocked, timeout_ms: 10_000))
    provider = Scripted.new([])
    {:ok, session} = Lemieux.start_session(session_opts(c, provider, h))
    :ok = Session.prompt(session, @task)
    assert_receive {:grant_worker, worker}
    LemieuxTest.SessionFixtures.cancel_and_await_down(session, worker)
    assert Scripted.requests(provider) == []
    GenServer.stop(session)
  end

  test "timeout ends a blocked lookup and dispatches the ordinary task", c do
    parent = self()

    blocked = fn _, _ ->
      send(parent, {:lookup, self()})
      Process.sleep(:infinity)
    end

    h = mount(Keyword.merge(c.opts, select: blocked, timeout_ms: 50))
    {result, [request]} = run(c, @task, [Scripted.complete("ok")], harness: h)
    assert_receive {:lookup, worker}
    refute Process.alive?(worker)
    assert excerpt(request) == ""
    assert {%{"outcome" => "timeout"}, _} = audit(result)
  end

  defp run_retry(c, opts \\ []) do
    {first, opts} = Keyword.pop_lazy(opts, :first, &Scripted.stream_timeout/0)
    policy = [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
    run(c, @task, [first, Scripted.complete("ok")], Keyword.put(opts, :provider_retry, policy))
  end

  defp run(c, prompt, responses, opts \\ []) do
    provider = Scripted.new(responses)
    harness = Keyword.get_lazy(opts, :harness, fn -> mount(c.opts) end)
    {:ok, result} = Lemieux.run(prompt, Keyword.merge(session_opts(c, provider, harness), opts))
    assert result.stop_reason == :stop
    {result, Scripted.requests(provider)}
  end

  defp mount(opts) do
    {:ok, harness} = Harness.assemble(Harness.new(), [{SourceMemory, opts}])
    harness
  end

  defp session_opts(c, provider, harness),
    do: [
      store: c.store,
      supervisor: c.runtime,
      harness: harness,
      provider: provider,
      model: "test:scripted",
      tools: [],
      system: nil
    ]

  defp audit(result) do
    receipt =
      result.entries |> Enum.filter(&(&1.payload["namespace"] == "source_memory")) |> List.last()

    request = result.entries |> Enum.filter(&(&1.type == :request)) |> List.last()
    {receipt.payload["value"], request.payload}
  end

  defp excerpt(request) do
    Enum.find_value(request.entries, "", fn entry ->
      if entry.payload["source"] == "source_memory", do: entry.payload["text"]
    end)
  end
end
