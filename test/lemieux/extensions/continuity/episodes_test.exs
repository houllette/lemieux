defmodule Lemieux.Extensions.Continuity.EpisodesTest do
  # The first request after a journal restart shares the 150 ms delivery
  # budget with projection and revalidation. Run it after parallel fixtures
  # so this exercises the default deadline, including on the oldest runtime.
  use ExUnit.Case, async: false

  import LemieuxTest.ContinuityFixtures

  alias Lemieux.Entry
  alias Lemieux.Extensions.{Continuity, SourceMemory}
  alias Lemieux.Memory
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Local
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session

  @moduletag :tmp_dir
  setup :setup_host

  test "a fresh reader knows its active task but neither the writer nor a lookup key", c do
    {writer, _} = open(c, answers(2))
    amber = say(writer, c.original)
    quartz = say(writer, c.corrected)
    GenServer.stop(writer)

    grant = history(c, c.scope)
    attrs = %{id: c.key, task: "job-17"}

    assert {:ok, rev} =
             Episodes.put(grant, attrs, [{c.id, amber, %{kind: :decision, excerpt: c.original}}])

    assert {:ok, _} =
             Episodes.put(grant, Map.put(attrs, :supersedes, [rev]), [
               {c.id, quartz, %{kind: :decision, excerpt: c.corrected}}
             ])

    stop_supervised!(c.scope)
    {reader, provider} = managed(c, history(c, c.scope), answers(1), id: "fresh")
    say(reader, c.task)
    [request] = Scripted.requests(provider)
    assert request.tools == []
    assert {:ok, receipt} = SourceMemory.receipt(reader, "continuity.recall")

    assert {:ok, %{"delivered" => true, "sources" => [ref]}} =
             Memory.receipt(reader, receipt["request_id"], "continuity.recall")

    assert ref["session_id"] == c.id and ref["entry_id"] == quartz.id
    assert [quote] = injected(request)
    assert quote =~ c.corrected and quote =~ quartz.id
    refute input(request) =~ "amber"
    GenServer.stop(reader)

    {other, provider} = managed(c, history(c, c.other), answers(1), id: "other-project")
    say(other, c.task)
    [request] = Scripted.requests(provider)
    assert injected(request) == []
    refute input(request) =~ ~r/amber|quartz/i
    assert {:ok, miss} = SourceMemory.receipt(other, "continuity.recall")

    assert {:ok, %{"delivered" => false, "added_bytes" => 0}} =
             Memory.receipt(other, miss["request_id"], "continuity.recall")

    GenServer.stop(other)
  end

  @tag :capture_log
  test "withdrawal invalidates only the affected answer and its inherited in-flight summary across restart",
       c do
    left = history(c, c.scope)
    right = history(c, c.other)
    {amber, a} = save(c, left, "writer-p", c.original)
    {_, b} = save(c, right, "writer-q", c.original)
    p = delayed(c, left, "reader-p", a)
    q = delayed(c, right, "reader-q", b)

    {quartz, _} = save(c, left, "editor", c.corrected, [amber])
    assert :ok = Episodes.forget(left, quartz)
    send(p.worker, :finish)
    send(q.worker, :finish)
    assert {:error, "summary inputs changed"} = Task.await(p.work)
    assert {:ok, %{summary: summary}} = Task.await(q.work)
    assert summary == c.summary
    for session <- [p.session, q.session], do: GenServer.stop(session)
    for scope <- [c.scope, c.other], do: stop_supervised!(scope)

    left = history(c, c.scope)
    right = history(c, c.other)
    {reader, provider} = managed(c, left, answers(5), resume: "reader-p")
    say(reader, c.task)
    assert cut(reader) == "ok"

    for request <- Scripted.requests(provider) do
      assert injected(request) == []
      refute input(request) =~ ~r/amber|quartz/i
    end

    GenServer.stop(reader)
    {reader, provider} = managed(c, right, answers(1), resume: "reader-q")
    say(reader, c.task)
    assert [quote] = injected(hd(Scripted.requests(provider)))
    assert quote =~ b.id and quote =~ c.original
    refute quote =~ a.id
    GenServer.stop(reader)
  end

  test "a retired source is also withheld in its own uncompacted session and after a clear", c do
    grant = history(c, c.scope)
    {owner, provider} = managed(c, grant, answers(4), id: c.id)
    source = say(owner, c.original)

    assert {:ok, rev} =
             Episodes.put(grant, %{id: c.key, task: "job-17"}, [
               {c.id, source, %{kind: :decision, excerpt: c.original}}
             ])

    say(owner, c.task)
    visible = List.last(Scripted.requests(provider))
    assert injected(visible) == [] and input(visible) =~ c.original
    assert :ok = Episodes.forget(grant, rev)
    say(owner, c.task)
    refute input(List.last(Scripted.requests(provider))) =~ c.original
    assert {:ok, _} = Session.clear(owner)
    say(owner, c.task)
    refute input(List.last(Scripted.requests(provider))) =~ c.original
    GenServer.stop(owner)
  end

  defp delayed(c, grant, id, source) do
    observer = self()

    finish = fn request ->
      send(observer, {:summarizing, id, self(), input(request)})

      receive do
        :finish -> Scripted.complete(c.summary)
      after
        :timer.minutes(1) -> Scripted.error(:abandoned)
      end
    end

    script =
      [Scripted.complete(c.original)] ++
        answers(3) ++ [Scripted.complete(c.summary)] ++ answers(3) ++ [finish]

    {session, provider} = managed(c, grant, script, id: id)
    say(session, c.task)
    assert [quote] = injected(hd(Scripted.requests(provider)))
    assert quote =~ source.id
    assert cut(session) == c.summary
    assert input(List.last(Scripted.requests(provider))) =~ c.original
    for prompt <- ~w(one two three), do: say(session, prompt)
    work = Task.async(fn -> Session.compact(session) end)
    assert_receive {:summarizing, ^id, worker, input}
    assert input =~ c.original
    %{session: session, worker: worker, work: work}
  end

  defp history(c, scope) do
    path = Path.join(c.tmp_dir, scope)
    server = start_supervised!({Local, scope: scope, path: path}, id: scope)

    {:ok, grant} =
      Episodes.new(
        backend: {Local, server},
        scope: scope,
        epoch: "one",
        authorize: fn _, _ -> :allow end
      )

    grant
  end

  defp save(c, grant, origin, text, parents \\ []) do
    entry = Entry.new(:user, %{"text" => text})
    attrs = %{id: c.key, task: "job-17", supersedes: parents}

    assert {:ok, rev} =
             Episodes.put(grant, attrs, [{origin, entry, %{kind: :decision, excerpt: text}}])

    {rev, entry}
  end

  defp managed(c, grant, script, opts) do
    policy = [
      authorize: fn id -> {:ok, id, "session", nil} end,
      episodes: [reader: fn _ -> {:ok, grant} end],
      focus: fn text, _ ->
        if text == c.task, do: {:episodes, %{task: "job-17", kind: :decision}}, else: :skip
      end
    ]

    open(c, script, Keyword.put(opts, :extensions, [{Continuity, policy}]))
  end
end
