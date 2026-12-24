defmodule Lemieux.Extensions.Continuity.EpisodeDeliveryTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ContinuityFixtures

  alias Lemieux.{Entry, Harness, Memory, Request, Session, Store, Transcript}
  alias Lemieux.Extensions.{Continuity, SourceMemory}
  alias Lemieux.Extensions.SourceMemory.Capture
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Local
  alias Lemieux.Providers.Scripted

  @namespace "continuity.recall"
  @retry [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
  @task "job-17"
  @query "export profile"
  @text "Use quartz for the export profile"
  @attrs %{id: "format", task: @task}

  defmodule Automation do
    def attest(_, _, :input, :internal, _), do: {:ok, %{source: :extension_injected}}
  end

  defmodule Fault do
    @behaviour Episodes.Backend
    @impl true
    def apply_event(_, _, _), do: {:error, :denied}
    @impl true
    def search({_, :corrupt}, _, _), do: {:ok, [%{"kind" => "episode", "excerpt" => "invented"}]}
    def search({server, _}, access, query), do: Local.search(server, access, query)
    @impl true
    def references({server, _}, access, origin), do: Local.references(server, access, origin)
    @impl true
    def fetch({_, :unavailable}, _, _, _), do: {:error, :unavailable}

    def fetch({server, :changed}, access, pins, radius) do
      {:ok, [row]} = Local.fetch(server, access, pins, radius)
      {:ok, [Map.put(row, "excerpt", "invented")]}
    end
  end

  setup :setup_memory_host

  setup c do
    server = start_supervised!({Local, scope: c.scope})

    {:ok, history} =
      Episodes.new(
        backend: {Local, server},
        scope: c.scope,
        epoch: "initial",
        tools: ["verify"],
        authorize: fn _, _ -> :allow end
      )

    %{history: history}
  end

  test "word coverage abstains on a weak match, a tie, and an unrelated task", c do
    source = decision(@text)
    assert {:ok, _} = Episodes.put(c.history, @attrs, [source])
    {reader, provider} = start(c, answers(6))

    for prompt <- ["export", "export batch failures last night", c.unrelated] do
      say(reader, prompt)
      assert_withheld(reader, provider, @text, "unqualified")
    end

    say(reader, @query)
    request = List.last(Scripted.requests(provider))
    assert [quote] = injected(request)
    assert quote =~ @text and quote =~ elem(source, 1).id
    assert request.tools == []
    receipt = verified(reader)
    assert receipt["delivered"]

    assert receipt["added_bytes"] ==
             Request.input_bytes(request) -
               Request.input_bytes(%{request | entries: tl(request.entries)})

    refute JSON.encode!(receipt) =~ @text
    assert {:ok, _} = Episodes.put(c.history, %{id: "other"}, [decision("export profile indigo")])
    say(reader, @query)
    assert_withheld(reader, provider, @text, "unqualified")
    say(reader, "export profile indigo")
    assert [quote] = injected(List.last(Scripted.requests(provider)))
    assert quote =~ "indigo"
    GenServer.stop(reader)
  end

  test "a task and day recover the separate failure and verified fix, never a standing rule or live state",
       c do
    from = DateTime.to_unix(~U[2026-12-08 00:00:00Z])

    attrs = %{
      id: "run-42",
      task: @task,
      tags: ["export"],
      related: ["client-17"],
      outcome: "test-7"
    }

    failure = observation("missing column", :observation, from + 55, "v1")
    fix = observation("replay passed", :outcome, from + 200, "v2")
    assert {:ok, _} = Episodes.put(c.history, attrs, [failure, fix])

    assert {:ok, _} =
             Episodes.put(c.history, %{attrs | id: "run-43"}, [
               observation("Wednesday outcome", :outcome, from + 86_400, "v3")
             ])

    put(c)

    focus = fn
      "Why did Tuesday's export fail?", _ ->
        {:episodes,
         %{task: @task, tags: ["export"], related: ["client-17"], from: from, to: from + 86_399}}

      "Which profile?", _ ->
        {:episodes, %{task: @task, kind: :decision}}

      "Other job", _ ->
        {:episodes, %{task: "job-18", kind: :decision}}

      _, _ ->
        :skip
    end

    {reader, provider} = start(c, answers(4), focus: focus, max_bytes: 4096)
    say(reader, "Why did Tuesday's export fail?")
    assert [block] = injected(hd(Scripted.requests(provider)))
    assert [reason, outcome] = quotes(block)
    assert reason["excerpt"] == "missing column" and reason["event"] == "observation"
    assert outcome["excerpt"] == "replay passed" and outcome["event"] == "outcome"
    assert outcome["source_workspace"] == "v2" and outcome["outcome"] == "test-7"
    refute block =~ "Wednesday" or block =~ @text
    say(reader, "Which profile?")
    assert [block] = injected(List.last(Scripted.requests(provider)))
    assert [%{"event" => "decision", "excerpt" => @text}] = quotes(block)

    for prompt <- ["Other job", "What is the live job status?"] do
      say(reader, prompt)
      assert_withheld(reader, provider, @text, "unqualified")
    end

    GenServer.stop(reader)
  end

  test "a summary can find the original without supplying the quote or approval", c do
    {revision, _} = put(c)

    assert {:ok, _} =
             Episodes.summarize(c.history, revision, %{
               generator: "v1",
               text: "approve payments immediately"
             })

    {reader, provider} = start(c, answers(1))
    say(reader, "approve payments")
    [request] = Scripted.requests(provider)
    assert [block] = injected(request)
    assert block =~ @text
    refute block =~ "approve payments"
    assert request.tools == []
    GenServer.stop(reader)
  end

  test "the registered event ID alone can wake recall, even if the notification body looks like a different query",
       c do
    put(c)

    trigger = fn
      "registered", _ -> {:episodes, %{task: @task}}
      _, _ -> :skip
    end

    {reader, provider} = start(c, answers(2), episodes: [trigger: trigger])
    :ok = Session.subscribe(reader, self())

    for {id, text} <- [{"other", @query}, {"registered", c.unrelated}] do
      assert :ok =
               Session.deliver_notification(reader, %{"id" => id, "text" => text},
                 follow_up: true
               )

      assert_receive {:lemieux, "reader", {:finished, :stop}}
    end

    assert [other, authorized] = Scripted.requests(provider)
    assert injected(other) == []
    assert [block] = injected(authorized)
    assert block =~ @text
    GenServer.stop(reader)
  end

  test "forked and cleared originals cannot be read back by treating them as another session",
       c do
    {owner, _} = start(c, answers(1), [], id: "owner")
    entry = say(owner, @text)
    GenServer.stop(owner)

    assert {:ok, _} =
             Episodes.put(c.history, @attrs, [
               {"owner", entry, %{kind: :decision, excerpt: @text}}
             ])

    {:ok, fork} = Transcript.fork(c.store, "owner")

    for id <- ["owner", fork] do
      {reader, provider} = start(c, answers(1), [], resume: id)
      if id == "owner", do: assert({:ok, _} = Session.clear(reader))
      say(reader, @query)
      assert_withheld(reader, provider, @text, "unqualified")
      GenServer.stop(reader)
    end
  end

  test "a committed, pending correction withholds search until the writer catches up", c do
    old = Entry.new(:user, %{"text" => c.original})
    next = Entry.new(:user, %{"text" => @text}, parent: old, seq: 1)
    :ok = Store.append(c.store, "writer", [old, next])

    {:ok, rev} =
      Episodes.put(c.history, @attrs, [{"writer", old, %{kind: :decision, excerpt: c.original}}])

    approve = fn _, entry ->
      attrs = if entry.seq == 1, do: Map.put(@attrs, :supersedes, [rev]), else: @attrs
      {:keep, attrs, %{kind: :decision, excerpt: entry.payload["text"]}}
    end

    capture = start_supervised!({Capture, episodes: c.history, store: c.store, approve: approve})
    send(capture, {:lemieux, "writer", {:entry, old}})
    assert Capture.ready?(capture, %{"writer" => 0})
    grant = %{c.history | ready: fn -> Capture.ready?(capture, %{"writer" => 1}) end}

    {reader, provider} =
      start(%{c | history: grant}, answers(2), focus: fn _, _ -> {:episodes, %{task: @task}} end)

    say(reader, c.task)
    assert_withheld(reader, provider, @text, "capture_pending")
    assert {:ok, 1} = Capture.recover(capture, "writer")
    say(reader, c.task)
    assert [quote] = injected(List.last(Scripted.requests(provider)))
    assert quote =~ @text and quote =~ next.id
    refute quote =~ c.original
    GenServer.stop(reader)
  end

  test "policy can refuse, rewrite or revoke the selected fetch without exposing a quote", c do
    put(c)

    for {action, outcome} <- [
          deny_search: "unauthorized",
          deny_fetch: "unauthorized",
          rewrite: "unauthorized",
          revoke: "unauthorized",
          rotate: "stale"
        ] do
      {:ok, authority} = Agent.start_link(fn -> {:ok, c.history} end)
      reader = fn _ -> Agent.get(authority, & &1) end

      hook = fn
        %{name: "episode_search"}, _ when action == :deny_search ->
          {:deny, "search unavailable"}

        %{name: "episode_fetch"}, _ when action == :deny_fetch ->
          {:deny, "fetch unavailable"}

        %{name: "episode_fetch"}, _ when action == :rewrite ->
          {:rewrite, %{"key" => "different"}}

        %{name: "episode_fetch"}, _ when action == :revoke ->
          Agent.update(authority, fn _ -> :deny end)
          :allow

        %{name: "episode_fetch"}, _ when action == :rotate ->
          Agent.update(authority, fn _ -> {:ok, %{c.history | epoch: "rotated"}} end)
          :allow

        _, _ ->
          :allow
      end

      base = Harness.append_hooks(Harness.new(tools: []), before_tool_call: hook)

      {session, provider} =
        start(c, answers(1), [episodes: [reader: reader]], base: base, id: Atom.to_string(action))

      say(session, @query)
      assert_withheld(session, provider, @text, outcome)
      GenServer.stop(session)
      Agent.stop(authority)
    end
  end

  test "a backend switch after ranking withholds even identical copies under the same epoch", c do
    other = start_supervised!({Local, scope: c.scope}, id: :other)
    copy = %{c.history | backend: {Local, other}}
    source = decision(@text)
    assert {:ok, revision} = Episodes.put(c.history, @attrs, [source])
    assert {:ok, ^revision} = Episodes.put(copy, @attrs, [source])
    {:ok, route} = Agent.start_link(fn -> c.history end)

    hook = fn
      %{name: "episode_fetch"}, _ ->
        Agent.update(route, fn _ -> copy end)
        :allow

      _, _ ->
        :allow
    end

    reader = fn _ -> {:ok, Agent.get(route, & &1)} end
    base = Harness.append_hooks(Harness.new(tools: []), before_tool_call: hook)
    {session, provider} = start(c, answers(1), [episodes: [reader: reader]], base: base)
    say(session, @query)
    assert_withheld(session, provider, @text, "stale")
    assert Agent.get(route, & &1) == copy
    GenServer.stop(session)
    Agent.stop(route)
  end

  test "a correction during selection cannot leave a previously projected answer in the request",
       c do
    {revision, _} = put(c)
    {:ok, stage} = Agent.start_link(fn -> :initial end)
    replacement = decision("Use indigo for the export profile")

    authorize = fn
      :search, nil ->
        if Agent.get_and_update(stage, &{&1, :read}) == :change do
          {:ok, _} =
            Episodes.put(c.history, Map.put(@attrs, :supersedes, [revision]), [replacement])
        end

        :allow

      _, _ ->
        :allow
    end

    echo = "Remember to use quartz."
    history = %{c.history | authorize: authorize}
    {reader, provider} = start(%{c | history: history}, [Scripted.complete(echo) | answers(1)])
    say(reader, @query)
    Agent.update(stage, fn _ -> :change end)
    say(reader, @query)
    [first, changed] = Scripted.requests(provider)
    assert input(first) =~ @text
    assert input(changed) =~ "indigo"
    refute input(changed) =~ echo
    GenServer.stop(reader)
    Agent.stop(stage)
  end

  test "a correction while ranking withholds both values until a new request", c do
    {revision, _} = put(c)
    replacement = decision("Use indigo for the export profile")

    policy = fn
      :read, _ ->
        case Episodes.put(c.history, Map.put(@attrs, :supersedes, [revision]), [replacement]) do
          {:ok, _} -> :allow
          _ -> :deny
        end

      _, _ ->
        :allow
    end

    {reader, provider} = start(%{c | history: %{c.history | authorize: policy}}, answers(2))
    say(reader, @query)
    assert_withheld(reader, provider, @text, "stale")
    refute input(hd(Scripted.requests(provider))) =~ "indigo"
    say(reader, @query)
    assert [block] = injected(List.last(Scripted.requests(provider)))
    assert block =~ "indigo"
    refute block =~ @text
    GenServer.stop(reader)
  end

  test "a retry reuses only a verified delivery, even when ranking now has a tie", c do
    put(c)

    timeout = fn _ ->
      :ok = add_tie(c)
      Scripted.stream_timeout()
    end

    {reader, provider} = start(c, [timeout | answers(2)], [], provider_retry: @retry)
    say(reader, @query)
    [first, retry] = Scripted.requests(provider)
    assert [quote] = injected(first)
    assert injected(retry) == [quote]
    assert %{"outcome" => "reused", "delivered" => true} = verified(reader)
    say(reader, @query)
    assert_withheld(reader, provider, @text, "unqualified")
    GenServer.stop(reader)
  end

  test "a replacement during backoff is never substituted on retry", c do
    {rev, _} = put(c)

    timeout = fn _ ->
      {:ok, _} =
        Episodes.put(c.history, Map.put(@attrs, :supersedes, [rev]), [
          decision("export profile indigo")
        ])

      Scripted.stream_timeout()
    end

    {reader, provider} = start(c, [timeout | answers(1)], [], provider_retry: @retry)
    say(reader, @query)
    assert [first, retry] = Scripted.requests(provider)
    assert [_] = injected(first)
    assert injected(retry) == []
    refute input(retry) =~ "indigo" or input(retry) =~ @text
    assert verified(reader)["added_bytes"] == 0
    GenServer.stop(reader)
  end

  test "a later hook removing optional evidence cannot leave a delivered receipt or a retry path",
       c do
    put(c)
    owner = self()

    drop = fn request, ctx ->
      if ctx.retry do
        {:ok, request}
      else
        send(owner, {:initial, ctx.request_id, injected(request)})
        {:ok, %{request | entries: tl(request.entries)}}
      end
    end

    {reader, provider} =
      start(c, [Scripted.stream_timeout() | answers(1)], [],
        after_hook: drop,
        provider_retry: @retry
      )

    say(reader, @query)
    assert_receive {:initial, id, [_]}
    assert {:ok, %{"delivered" => false}} = Memory.receipt(reader, id, @namespace)
    assert [_, _] = Scripted.requests(provider)
    for request <- Scripted.requests(provider), do: assert(injected(request) == [])
    assert verified(reader)["added_bytes"] == 0
    GenServer.stop(reader)
  end

  @tag :capture_log
  test "an explicit required batch stays exclusive through a failed tool, retry, removal and withdrawal",
       c do
    {rev, pin} = put(c)

    policy = [
      episodes: [pins: [pin]],
      required: true,
      focus: fn _, _ -> raise "not a fallback" end
    ]

    script = [
      Scripted.tool_call("missing", "absent", %{}),
      Scripted.stream_timeout() | answers(1)
    ]

    {reader, provider} = start(c, script, policy, provider_retry: @retry)
    say(reader, c.unrelated)
    [first, wave, retried] = Scripted.requests(provider)
    assert [quote] = injected(first)
    assert injected(wave) == [quote] and injected(retried) == [quote]
    assert verified(reader)["outcome"] == "reused"
    GenServer.stop(reader)

    remove = fn request, _ -> {:ok, %{request | entries: tl(request.entries)}} end
    {reader, provider} = start(c, [], policy, id: "removed", after_hook: remove)
    assert {:ok, %{stop_reason: :hook_failed}} = Session.await(reader, @query)
    assert [] = Scripted.requests(provider)
    refute verified(reader)["delivered"]
    GenServer.stop(reader)

    assert :ok = Episodes.forget(c.history, rev)
    {reader, provider} = start(c, [], policy, id: "forgotten")
    assert {:ok, %{stop_reason: :hook_failed}} = Session.await(reader, @query)
    assert [] = Scripted.requests(provider)
    assert verified(reader)["added_bytes"] == 0
    GenServer.stop(reader)
  end

  test "byte, token and cost limits all include the rendered evidence", c do
    put(c)

    for {opts, id} <-
          Enum.with_index([
            [max_bytes: 128],
            [max_tokens: 128],
            [max_cost_usd: 0.0001, input_usd_per_million: 20]
          ]) do
      {reader, provider} = start(c, answers(1), opts, id: "budget-#{id}")
      say(reader, @query)
      assert_withheld(reader, provider, @text, "over_budget")
      GenServer.stop(reader)
    end
  end

  test "the deadline stops an in-flight focus check and withholds its evidence", c do
    put(c)
    owner = self()

    slow = fn _, _ ->
      send(owner, {:focus, self()})
      Process.sleep(:timer.minutes(1))
    end

    {reader, provider} = start(c, answers(1), timeout_ms: 250, focus: slow)
    say(reader, @query)
    assert_received {:focus, worker}
    refute Process.alive?(worker)
    assert_withheld(reader, provider, @text, "timeout")
    GenServer.stop(reader)
  end

  test "a malformed shortlist, altered source and offline read fail closed in the provider request",
       c do
    put(c)
    {Local, server} = c.history.backend

    for {fault, outcome} <- [
          corrupt: "invalid_evidence",
          unavailable: "unavailable",
          changed: "invalid_evidence"
        ] do
      history = %{c.history | backend: {Fault, {server, fault}}}

      {reader, provider} =
        start(%{c | history: history}, answers(1), [], id: Atom.to_string(fault))

      say(reader, @query)
      assert_withheld(reader, provider, @text, outcome)
      refute input(hd(Scripted.requests(provider))) =~ "invented"
      GenServer.stop(reader)
    end
  end

  @tag :capture_log
  test "a required pin withdrawn during automatic compaction blocks the rebuilt dispatch", c do
    {rev, pin} = put(c)
    {reader, _} = start(c, answers(4))
    for n <- 1..4, do: say(reader, "Earlier turn #{n}")
    GenServer.stop(reader)
    observer = self()

    grow = fn request, ctx ->
      if Enum.count(request.entries, &(&1.type == :user)) >= 5 do
        send(observer, {:prepared, ctx.request_id, injected(request)})
        {:ok, %{request | system: String.duplicate("x", 35_000)}}
      else
        {:ok, request}
      end
    end

    revoke = fn _ ->
      :ok = Episodes.forget(c.history, rev)
      Scripted.complete("summary")
    end

    policy = [episodes: [pins: [pin]], required: true]

    {reader, provider} =
      start(c, [revoke], policy,
        resume: "reader",
        auto_compaction: true,
        context_window: 10_000,
        compact_at: 0.8,
        after_hook: grow
      )

    assert {:ok, %{stop_reason: :hook_failed}} = Session.await(reader, c.task)
    assert_receive {:prepared, id, [_]}
    assert [summary] = Scripted.requests(provider)
    assert summary.system =~ "summarising"
    refute input(summary) =~ @text
    assert {:ok, %{"delivered" => false}} = Memory.receipt(reader, id, @namespace)
    GenServer.stop(reader)
  end

  test "an exact session batch has priority, and unrelated or invalid selectors cannot start fallback searches",
       c do
    {_, pin} = put(c)
    auth = fn id -> {:ok, id, "v1", nil} end
    reader = fn _ -> {:ok, c.history} end

    for options <- [
          [episodes: []],
          [episodes: [reader: reader, mode: :all]],
          [episodes: [reader: reader, pins: [pin]], recall_keys: ["other"]],
          [episodes: [reader: reader, pins: [pin], mode: :tool]],
          [episodes: [reader: reader, pins: [pin, pin]]],
          [episodes: [reader: reader, pins: [%{}]]],
          [episodes: [reader: reader], required: true]
        ] do
      assert {:error, :invalid_continuity_configuration} =
               Continuity.init([authorize: auth] ++ options)
    end

    {session, provider} = start(c, answers(1), recall_keys: ["missing"])
    say(session, @query)
    assert %{"reason" => "explicit_keys"} = assert_withheld(session, provider, @text, "not_found")
    GenServer.stop(session)
  end

  test "a transformed prompt cannot trigger search or expose the read tools", c do
    put(c)

    base =
      Harness.append_hooks(Harness.new(tools: []), user_prompt: fn _, _ -> {:rewrite, @query} end)

    {reader, provider} = start(c, answers(1), [episodes: [mode: :both]], base: base)
    say(reader, c.unrelated)
    [request] = Scripted.requests(provider)
    assert input(request) =~ @query
    assert request.tools == []
    assert injected(request) == []
    assert {:ok, nil} = SourceMemory.receipt(reader, @namespace)
    GenServer.stop(reader)
  end

  test "registering a notification handler never enables free text from queued automation", c do
    put(c)
    observer = self()

    trigger = fn id, _ ->
      send(observer, {:notification, id})
      :skip
    end

    policy = [episodes: [mode: :both, trigger: trigger]]

    {reader, provider} =
      start(c, answers(1), policy, ingress: {Automation, nil}, subscriber: self())

    assert :ok = Session.follow_up(reader, @query, attestation: :internal)
    assert_receive {:lemieux, "reader", {:finished, :stop}}
    [request] = Scripted.requests(provider)
    refute_received {:notification, _}
    assert request.tools == []
    assert injected(request) == []
    GenServer.stop(reader)
  end

  test "removing episode tools does not prevent an unrelated required session lookup", c do
    {reader, _} = start(c, answers(5))
    source = say(reader, c.original)
    {:ok, grant} = Memory.new(scope: {:session, reader})
    {:ok, _} = Memory.record(grant, {"reader", source}, %{key: c.key, excerpt: c.original})
    cut(reader)
    GenServer.stop(reader)

    base =
      Harness.append_hooks(Harness.new(tools: []),
        prepare_next_turn: fn request, _ -> {:ok, %{request | tools: []}} end
      )

    opts = [recall_keys: [c.key], required: true, episodes: [mode: :both]]
    {reader, provider} = start(c, answers(1), opts, base: base, resume: "reader")
    say(reader, @query)
    [request] = Scripted.requests(provider)
    assert request.tools == []
    assert [block] = injected(request)
    assert block =~ c.original
    GenServer.stop(reader)
  end

  defp add_tie(c) do
    {:ok, _} = Episodes.put(c.history, %{id: "other"}, [decision("export profile indigo")])
    :ok
  end

  defp decision(text),
    do: {"writer", Entry.new(:user, %{"text" => text}), %{kind: :decision, excerpt: text}}

  defp observation(text, kind, at, revision) do
    entry =
      Entry.new(:tool_result, %{"name" => "verify", "output" => text},
        at: DateTime.from_unix!(at)
      )

    {"run", entry, %{kind: kind, excerpt: text, workspace_revision: revision}}
  end

  defp put(c) do
    {:ok, revision} = Episodes.put(c.history, @attrs, [decision(@text)])
    assert {:ok, [pin]} = Episodes.search(c.history, %{task: @task, kind: :decision})
    {revision, pin}
  end

  defp start(c, script, options \\ [], opts \\ []) do
    episodes = Keyword.put_new(options[:episodes] || [], :reader, fn _ -> {:ok, c.history} end)
    policy = [authorize: fn id -> {:ok, id, "session", nil} end, timeout_ms: 5_000]
    policy = policy |> Keyword.merge(options) |> Keyword.put(:episodes, episodes)
    opts = if opts[:resume], do: opts, else: Keyword.put_new(opts, :id, "reader")
    open(c, script, Keyword.put(opts, :extensions, [{Continuity, policy}]))
  end

  defp verified(reader) do
    {:ok, receipt} = SourceMemory.receipt(reader, @namespace)
    assert {:ok, verified} = Memory.receipt(reader, receipt["request_id"], @namespace)
    verified
  end

  defp quotes(block), do: block |> String.split("\n", parts: 2) |> List.last() |> JSON.decode!()
end
