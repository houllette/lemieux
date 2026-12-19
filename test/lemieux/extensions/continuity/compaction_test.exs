defmodule Lemieux.Extensions.Continuity.CompactionTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ContinuityFixtures

  alias Lemieux.Clock.Manual
  alias Lemieux.Compaction
  alias Lemieux.Contract
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.Continuity
  alias Lemieux.Extensions.Continuity.Projection
  alias Lemieux.Extensions.SourceMemory.{Capture, Index}
  alias Lemieux.Harness
  alias Lemieux.Memory
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Transcript

  @moduletag :tmp_dir
  setup :setup_host

  defmodule Framed do
    @moduledoc false
    @behaviour Compaction

    @impl true
    defdelegate plan(state, entries, opts), to: Compaction
    @impl true
    defdelegate applied(state, entries, opts), to: Compaction
    @impl true
    defdelegate conversation?(state, entries), to: Compaction
    @impl true
    defdelegate summary(state, entries), to: Compaction
    @impl true
    defdelegate sections(state, summary), to: Compaction
    @impl true
    def instructions(prefix, previous, _opts), do: "#{prefix} recap #{previous}"
    @impl true
    def with_summary("uppercase", system, summary) when is_binary(summary),
      do: "#{system} #{String.upcase(summary)}"

    def with_summary(prefix, system, summary), do: "#{system} #{prefix} history #{summary}"
  end

  test "withdrawing the exact key removes the summary from resume and the next summarizer", c do
    {session, provider} =
      managed(c, answers(4) ++ [Scripted.complete(c.summary), Scripted.complete(c.original)])

    source = say(session, c.original)
    row = record(c, session, source)
    assert cut(session) == c.summary
    assert Session.summarized_entry_ids(session, [source.id]) == [source.id]
    say(session, c.task)
    valid = List.last(Scripted.requests(provider))
    assert valid.system =~ c.summary
    refute Enum.any?(valid.entries, &(&1.id == source.id))

    assert Enum.any?(
             Session.snapshot(session).entries,
             &(&1.type == :assistant and JSON.encode!(&1.payload) =~ c.original)
           )

    [cut] = cuts(session)
    assert cut["request_id"] == List.last(summaries(session))["id"]
    assert cut["from"] && cut["to"]

    assert %{
             "version" => 1,
             "generator" => "test:scripted",
             "previous" => nil,
             "sources" => [ref]
           } = cut["provenance"]

    assert ref["entry_id"] == source.id
    assert ref["revision"] == row["revision"]
    refute JSON.encode!(cut["provenance"]) =~ c.original

    assert :ok = withdraw(c, session, source)
    GenServer.stop(session)

    {resumed, provider} = managed(c, answers(5), resume: c.id)
    assert {:error, :not_found} = Memory.recall(grant(resumed), [c.key])
    say(resumed, c.unrelated)
    assert cut(resumed) == "ok"
    [ordinary | _] = requests = Scripted.requests(provider)
    refute input(ordinary) =~ c.original
    refute input(List.last(requests)) =~ c.original
    assert injected(ordinary) == []
    assert List.last(cuts(resumed))["provenance"]["previous"] == nil
    GenServer.stop(resumed)

    {:ok, history} = Store.read(c.store, c.id)
    assert source in history
    assert Enum.any?(history, &(&1.type == :compaction and &1.payload == cut))
  end

  test "custom summary formatting cannot hide a dependency of a retained answer", c do
    base = Harness.new(tools: [], compaction: {Framed, "uppercase"})
    echo = "Use the amber profile"

    script =
      answers(4) ++
        [Scripted.complete(c.summary), Scripted.complete(echo), Scripted.complete("Three seats")] ++
        answers(1)

    # Make the formatted summary the only source of the model's answer.
    skip_old_answers = fn request, _ ->
      if String.contains?(request.system, String.upcase(c.summary)) do
        entries = Enum.reject(request.entries, &(&1.type == :assistant))
        {:ok, %{request | entries: entries, context: %{summary_supplied?: false}}}
      else
        {:ok, request}
      end
    end

    {session, provider} = managed(c, script, base: base, after_hook: skip_old_answers)
    source = say(session, c.original)
    record(c, session, source)
    assert cut(session) == c.summary
    say(session, c.task)
    assert List.last(Scripted.requests(provider)).system =~ String.upcase(c.summary)

    audited =
      Session.snapshot(session).entries |> Enum.filter(&(&1.type == :request)) |> List.last()

    assert audited.payload["summary_supplied"]
    assert :ok = withdraw(c, session, source)
    say(session, c.unrelated)
    refute input(List.last(Scripted.requests(provider))) =~ echo
    say(session, "Continue")
    assert input(List.last(Scripted.requests(provider))) =~ "Three seats"
    GenServer.stop(session)
  end

  test "a redacted source does not retire answers generated after withdrawal", c do
    {session, provider} =
      managed(
        c,
        [Scripted.complete(c.original), Scripted.complete("Seats are available")] ++ answers(1)
      )

    source = say(session, c.original)
    record(c, session, source)
    assert :ok = withdraw(c, session, source)
    say(session, c.unrelated)
    say(session, "How many?")
    last = List.last(Scripted.requests(provider))
    refute input(last) =~ c.original
    assert input(last) =~ "Seats are available"
    GenServer.stop(session)
  end

  test "a second cut inherits dependencies and survives an unrelated edit but not a correction",
       c do
    script =
      answers(4) ++
        [Scripted.complete(c.summary)] ++
        answers(3) ++
        [Scripted.complete("Keep using the agreed profile")] ++ answers(3)

    base = Harness.new(tools: [], compaction: {Framed, "concise"})
    {session, provider} = managed(c, script, base: base)
    source = say(session, c.original)
    record(c, session, source)
    cut(session)
    assert cut(session) == "Keep using the agreed profile"
    assert List.last(Scripted.requests(provider)).system == "concise recap #{c.summary}"
    [first, second] = cuts(session)
    assert second["provenance"]["sources"] == first["provenance"]["sources"]
    assert second["provenance"]["previous"] == first["request_id"]

    other = say(session, c.unrelated)

    assert {:ok, _} =
             Memory.record(grant(session), {c.id, other}, %{key: "seats", excerpt: c.unrelated})

    change = say(session, c.corrected)
    assert List.last(Scripted.requests(provider)).system =~ "concise history Keep using"

    assert {:ok, _} =
             Memory.record(grant(session), {c.id, change}, %{
               key: c.key,
               excerpt: c.corrected,
               previous_entry_id: source.id
             })

    say(session, c.task)
    last = List.last(Scripted.requests(provider))
    refute last.system =~ "agreed profile"
    assert input(last) =~ c.corrected
    GenServer.stop(session)
  end

  test "managed history is bound to the live epoch and stops at clear and fork", c do
    {:ok, policy} = Agent.start_link(fn -> {:ok, c.scope, "one", nil} end)
    opts = [authorize: fn _ -> Agent.get(policy, & &1) end]

    {session, provider} =
      managed(c, answers(4) ++ [Scripted.complete(c.summary)] ++ answers(2), opts)

    source = say(session, c.original)
    record(c, session, source)
    cut(session)
    {:ok, fork} = Transcript.fork(c.store, c.id)
    {child, child_provider} = managed(c, answers(1), [resume: fork] ++ opts)
    say(child, c.task)
    refute input(hd(Scripted.requests(child_provider))) =~ c.original
    GenServer.stop(child)

    Agent.update(policy, fn _ -> {:ok, c.scope, "two", nil} end)
    say(session, c.task)
    refute input(List.last(Scripted.requests(provider))) =~ c.original
    assert {:ok, _} = Session.clear(session)
    Agent.update(policy, fn _ -> {:ok, c.scope, "one", nil} end)
    say(session, c.task)
    refute input(List.last(Scripted.requests(provider))) =~ c.original
    GenServer.stop(session)
  end

  test "unmanaged history is unverifiable even under a valid current grant", c do
    {session, _} = open(c, answers(4) ++ [Scripted.complete(c.summary)])
    say(session, c.original)
    cut(session)
    GenServer.stop(session)
    {resumed, provider} = managed(c, answers(1), resume: c.id)
    say(resumed, c.unrelated)
    refute input(hd(Scripted.requests(provider))) =~ c.original
    GenServer.stop(resumed)
  end

  test "digest-only snapshots keep answers generated after the summary was withheld", c do
    script =
      answers(4) ++
        [Scripted.complete(c.summary), Scripted.complete("Three seats")] ++ answers(1)

    {session, provider} = managed(c, script, evidence: :digests)
    source = say(session, c.original)
    record(c, session, source)
    assert cut(session) == c.summary
    assert :ok = withdraw(c, session, source)
    say(session, c.unrelated)
    say(session, "Continue")
    last = List.last(Scripted.requests(provider))
    refute input(last) =~ c.original
    assert input(last) =~ "Three seats"
    GenServer.stop(session)
  end

  test "digest-only retention keeps answers produced after a clear", c do
    script = [Scripted.complete("old"), Scripted.complete("fresh context")] ++ answers(1)
    {session, provider} = managed(c, script, evidence: :digests)
    say(session, c.original)
    assert {:ok, _} = Session.clear(session)
    say(session, c.unrelated)
    say(session, "Continue")
    last = List.last(Scripted.requests(provider))
    refute input(last) =~ c.original
    assert input(last) =~ "fresh context"
    GenServer.stop(session)
  end

  test "a managed cut needs its complete manifest and original summarizer request", c do
    {session, _} = managed(c, answers(4) ++ [Scripted.complete(c.summary)])
    source = say(session, c.original)
    record(c, session, source)
    cut(session)
    entries = Session.snapshot(session).entries
    [cut] = cuts(session)
    GenServer.stop(session)
    {:ok, policy} = Continuity.init(authorize: fn _ -> {:ok, c.scope, "one", nil} end)
    context = %{model: "test:scripted", session_id: c.id, through: List.last(entries).seq}
    assert Projection.new(policy, entries, context).previous == cut
    request = Enum.find(entries, &(&1.type == :request and &1.payload["kind"] == "compaction"))
    assert Projection.new(policy, List.delete(entries, request), context).previous == nil

    for damaged <- [
          Map.delete(cut, "provenance"),
          Map.put(cut, "summary", "rewritten"),
          edit_cut(cut, ["provenance", "sources"], nil),
          edit_cut(cut, ["provenance", "previous"], "missing"),
          edit_cut(cut, ["to"], "missing")
        ] do
      copy =
        Enum.map(entries, fn
          %{type: :compaction} = entry -> %{entry | payload: damaged}
          entry -> entry
        end)

      assert Projection.new(policy, copy, context).previous == nil
    end
  end

  test "expiry after a successful cut invalidates it before the next dispatch", c do
    {session, provider} = managed(c, answers(4) ++ [Scripted.complete(c.summary)] ++ answers(2))
    source = say(session, c.original)
    record(c, session, source)
    cut(session)
    say(session, c.task)
    assert List.last(Scripted.requests(provider)).system =~ c.original

    name = Storage.namespace(c.id)
    {:ok, doc} = Session.document(session, name)
    expired = put_in(doc.value, ["slots", c.key, "active", "expires_at"], 1)
    assert {:ok, _} = Session.put_document(session, name, doc.revision, expired)
    say(session, c.task)
    refute input(List.last(Scripted.requests(provider))) =~ c.original
    GenServer.stop(session)
  end

  defp edit_cut(cut, keys, value) do
    changed = cut |> Map.delete("provenance_sha256") |> put_in(keys, value)
    Map.put(changed, "provenance_sha256", Contract.digest(changed))
  end

  test "a withdrawn visible source and its derived tool output are withheld without orphaning a call",
       c do
    args = %{"action" => "recall", "key" => c.key, "lifetime" => "session"}

    script =
      [Scripted.complete("ok"), Scripted.tool_call("past", "agent_memory", args)] ++ answers(6)

    {session, provider} = managed(c, script, agent_memory: [mode: :session])
    source = say(session, c.original)
    record(c, session, source)
    say(session, c.task)
    result = Enum.find(Session.snapshot(session).entries, &(&1.type == :tool_result))
    assert result.payload["output"] =~ c.original
    assert :ok = withdraw(c, session, source)
    say(session, c.unrelated)
    cut(session)

    for request <- [
          Enum.at(Scripted.requests(provider), 3),
          List.last(Scripted.requests(provider))
        ] do
      refute input(request) =~ c.original
      assert Enum.any?(request.entries, &(&1.id == source.id))
      assert Enum.any?(request.entries, &(&1.id == result.id and &1.payload["call_id"] == "past"))

      assert Enum.any?(
               request.entries,
               &match?(%{type: :assistant, payload: %{"tool_calls" => [%{"id" => "past"}]}}, &1)
             )
    end

    GenServer.stop(session)
  end

  test "an expired captured source cannot enter the next request or a new summary", c do
    index = start_supervised!(Index)

    approve = fn _, entry ->
      if entry.payload["text"] == c.original,
        do: {:keep, c.scope, %{key: c.key, excerpt: c.original, expires_at: 1}},
        else: :skip
    end

    capture = start_supervised!({Capture, index: index, store: c.store, approve: approve})
    {session, provider} = managed(c, answers(6), subscriber: capture, capture: capture)
    source = say(session, c.original)
    say(session, c.task)
    cut(session)
    assert {:error, :stale} = Index.lookup(index, c.scope, [c.key], nil)
    assert input(hd(Scripted.requests(provider))) =~ c.original

    for request <- tl(Scripted.requests(provider)) do
      refute input(request) =~ c.original
      assert Enum.any?(request.entries, &(&1.id == source.id))
    end

    GenServer.stop(session)
  end

  test "a denied grant prevents a new summary call and leaves the session usable", c do
    {session, provider} = managed(c, answers(5), authorize: fn _ -> :deny end)
    for prompt <- ~w(first second third fourth), do: say(session, prompt)
    assert {:error, :stale_compaction} = Session.compact(session)
    assert Session.snapshot(session).status == :idle
    assert summaries(session) == []
    say(session, c.unrelated)
    assert length(Scripted.requests(provider)) == 5
    assert input(List.last(Scripted.requests(provider))) =~ c.unrelated
    GenServer.stop(session)
  end

  test "a retired model-selected span cannot return in call arguments or the answer to that input",
       c do
    args = %{
      "action" => "record",
      "key" => c.key,
      "lifetime" => "session",
      "excerpt" => c.original
    }

    script =
      [Scripted.tool_call("save", "agent_memory", args), Scripted.complete(c.original)] ++
        answers(1)

    {session, provider} = managed(c, script, agent_memory: [mode: :session])
    source = say(session, c.original)
    assert {:ok, [_]} = Memory.recall(grant(session), [c.key])
    assert input(List.last(Scripted.requests(provider))) =~ "recorded"
    assert :ok = withdraw(c, session, source)
    say(session, c.unrelated)
    last = List.last(Scripted.requests(provider))
    refute input(last) =~ c.original
    assert input(last) =~ c.unrelated
    assert Enum.any?(last.entries, &(&1.payload["call_id"] == "save"))
    GenServer.stop(session)
  end

  @tag :capture_log
  test "cancellation disarms a delayed summary and leaves the original conversation intact", c do
    clock = start_supervised!(Manual)
    failure = Scripted.http_error(503)

    {session, provider} =
      managed(c, answers(4) ++ [failure],
        clock: clock,
        provider_retry: [max_attempts: 2],
        subscriber: self()
      )

    for prompt <- ~w(one two three four), do: say(session, prompt)
    task = Task.async(fn -> Session.compact(session) end)
    assert_receive {:lemieux, _, {:entry, %{type: :error, payload: %{"retrying" => true}}}}
    assert :ok = Session.cancel(session)
    assert {:error, :cancelled} = Task.await(task)
    Manual.advance(clock, :timer.minutes(1), settle: session)
    assert length(Scripted.requests(provider)) == 5
    assert cuts(session) == []
    assert Session.snapshot(session).status == :idle
    GenServer.stop(session)
  end

  @tag :capture_log
  test "a retained plan rechecks its original cut during retry backoff", c do
    clock = start_supervised!(Manual)
    limiter = start_supervised!({Lemieux.ProviderLimiter, clock: clock})
    failure = Scripted.http_error(503, headers: [{"retry-after", "60"}])

    {session, provider} =
      managed(c, answers(4) ++ [failure, Scripted.complete("clean")],
        clock: clock,
        provider_limiter: limiter,
        provider_retry: [max_attempts: 2],
        subscriber: self()
      )

    source = say(session, c.original)
    record(c, session, source)
    for prompt <- ~w(one two three), do: say(session, prompt)

    task = Task.async(fn -> Session.compact(session) end)
    assert_receive {:lemieux, _, {:entry, %{type: :error, payload: %{"retrying" => true}}}}
    assert :ok = withdraw(c, session, source)
    Manual.advance(clock, :timer.minutes(1), settle: [limiter, session])
    assert {:ok, %{summary: "clean"}} = Task.await(task)
    [first, retry] = Enum.take(Scripted.requests(provider), -2)
    assert input(first) =~ c.original
    refute input(retry) =~ c.original
    assert Enum.map(first.entries, & &1.id) == Enum.map(retry.entries, & &1.id)
    assert length(summaries(session)) == 2
    assert [cut] = cuts(session)
    assert cut["provenance"]["sources"] == []
    GenServer.stop(session)
  end

  @tag :capture_log
  test "a late completion cannot publish retired dependencies and still settles its usage", c do
    owner = self()

    delayed = fn _ ->
      send(owner, {:summarizing, self()})

      receive do
        :finish ->
          Scripted.complete(c.summary, usage: %{"input_tokens" => 11, "output_tokens" => 6})
      after
        :timer.minutes(1) -> Scripted.error(:abandoned)
      end
    end

    {session, provider} = managed(c, answers(4) ++ [delayed] ++ answers(1))
    source = say(session, c.original)
    record(c, session, source)
    for prompt <- ~w(one two three), do: say(session, prompt)
    task = Task.async(fn -> Session.compact(session) end)
    assert_receive {:summarizing, worker}
    assert :ok = withdraw(c, session, source)
    send(worker, :finish)
    assert {:error, _reason} = Task.await(task)
    assert cuts(session) == []

    assert Enum.any?(
             Session.snapshot(session).entries,
             &(&1.type == :error and &1.usage["input_tokens"] == 11)
           )

    say(session, c.unrelated)
    refute input(List.last(Scripted.requests(provider))) =~ c.original
    GenServer.stop(session)
  end

  defp managed(c, script, opts \\ []) do
    {policy, opts} = Keyword.split(opts, [:authorize, :capture, :agent_memory])
    policy = Keyword.put_new(policy, :authorize, fn _ -> {:ok, c.scope, "one", nil} end)
    open(c, script, [extensions: [{Continuity, policy}]] ++ opts)
  end

  defp cuts(session),
    do: for(e <- Session.snapshot(session).entries, e.type == :compaction, do: e.payload)

  defp summaries(session),
    do:
      for(
        e <- Session.snapshot(session).entries,
        e.type == :request,
        e.payload["kind"] == "compaction",
        do: e.payload
      )
end
