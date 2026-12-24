defmodule Lemieux.Extensions.Continuity.IsolationTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ContinuityFixtures

  alias Lemieux.{Entry, Memory, Session, Store}
  alias Lemieux.Extensions.Continuity
  alias Lemieux.Extensions.SourceMemory.{Capture, Index}
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir
  setup :setup_host

  @tag :capture_log
  @tag :disk_index
  test "identical decisions in two projects have independent citations and delayed summaries",
       c do
    {index, capture, opts} = start(c)
    a = summarizing(c, c.id, opts)
    b = summarizing(c, c.other_id, opts)
    refute a.source.id == b.source.id

    # A second authorized writer can commit a correction while the first
    # session is waiting for its summarizer. Both projects used the same words.
    change = Entry.new(:user, %{"text" => c.corrected}, meta: %{"replaces" => a.source.id})
    assert :ok = Store.append(c.store, "editor", [change])
    assert {:ok, 0} = Capture.recover(capture, "editor")
    assert {:ok, [current]} = Index.lookup(index, c.scope, [c.key], nil)
    assert current["entry_id"] == change.id
    assert :ok = Index.forget(index, c.scope, change.id)
    send(a.worker, :finish)
    send(b.worker, :finish)
    assert {:error, "summary inputs changed"} = Task.await(a.work)
    assert {:ok, %{summary: summary}} = Task.await(b.work)
    assert summary == c.summary
    for session <- [a.session, b.session], do: GenServer.stop(session)

    stop_supervised!(Capture)
    stop_supervised!(Index)
    {index, capture, opts} = start(c)
    for id <- [c.id, c.other_id, "editor"], do: assert({:ok, _} = Capture.recover(capture, id))
    assert {:error, :not_found} = Index.lookup(index, c.scope, [c.key], nil)
    {left, provider} = open(c, answers(5), [resume: c.id] ++ opts)
    say(left, c.task)
    [missing] = Scripted.requests(provider)

    assert {:ok, %{"outcome" => "not_found", "added_bytes" => 0, "sources" => []}} =
             Memory.receipt(left, missing.context.request_id, "continuity.recall")

    assert cut(left) == "ok"

    for req <- Scripted.requests(provider) do
      refute input(req) =~ ~r/amber|quartz/i
      assert injected(req) == []
    end

    {right, provider} = open(c, answers(1), [resume: c.other_id] ++ opts)
    say(right, c.task)
    [request] = Scripted.requests(provider)
    assert [quote] = injected(request)
    assert quote =~ c.original and quote =~ b.source.id
    refute quote =~ a.source.id or quote =~ change.id or quote =~ "quartz"

    assert {:ok, %{"delivered" => true, "sources" => [ref]}} =
             Memory.receipt(right, request.context.request_id, "continuity.recall")

    assert ref["entry_id"] == b.source.id and ref["session_id"] == c.other_id
    for session <- [left, right], do: GenServer.stop(session)
  end

  defp start(c) do
    grants = %{c.id => c.scope, c.other_id => c.other, "editor" => c.scope}

    approve = fn origin, entry ->
      if entry.payload["text"] in [c.original, c.corrected] do
        {:keep, Map.fetch!(grants, origin),
         %{
           key: c.key,
           excerpt: entry.payload["text"],
           supersedes: List.wrap(entry.meta["replaces"])
         }}
      else
        :skip
      end
    end

    index = start_supervised!({Index, path: Path.join(c.tmp_dir, "index")})

    capture =
      start_supervised!({Capture, store: c.store, index: index, approve: approve, tools: []})

    authorize = fn id -> {:ok, Map.fetch!(grants, id), "epoch", nil} end
    focus = fn query, _ -> if query == c.task, do: {:ok, [c.key]}, else: :skip end

    extension =
      {Continuity, authorize: authorize, focus: focus, capture: capture, timeout_ms: 5_000}

    {index, capture, [subscriber: capture, extensions: [extension]]}
  end

  defp summarizing(c, id, opts) do
    owner = self()

    delayed = fn request ->
      send(owner, {:ready, id, self(), input(request)})

      receive do
        :finish -> Scripted.complete(c.summary)
      after
        :timer.minutes(1) -> Scripted.error(:abandoned)
      end
    end

    script = answers(4) ++ [Scripted.complete(c.summary)] ++ answers(3) ++ [delayed]
    {session, _} = open(c, script, [id: id] ++ opts)
    source = say(session, c.original)
    assert cut(session) == c.summary
    for prompt <- ~w(one two three), do: say(session, prompt)
    work = Task.async(fn -> Session.compact(session) end)
    assert_receive {:ready, ^id, worker, prompt}
    assert prompt =~ c.original
    %{session: session, source: source, worker: worker, work: work}
  end
end
