defmodule Lemieux.Extensions.Continuity.LocalFocusTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ContinuityFixtures
  alias Lemieux.Extensions.{Continuity, Planning, Workflow}
  alias Lemieux.Extensions.Continuity.EpisodeReader
  alias Lemieux.Memory
  alias Lemieux.Memory.Episodes.Local
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session

  @moduletag :tmp_dir
  setup :setup_host

  defp local do
    {Continuity,
     authorize: fn id -> {:ok, id, "host-v1", nil} end,
     timeout_ms: 5_000,
     agent_memory: [mode: :session],
     focus: :local}
  end

  defp assert_unqualified(session, request) do
    assert {:ok, %{"outcome" => "unqualified", "added_bytes" => 0, "sources" => []}} =
             Memory.receipt(session, request.context.request_id, "continuity.recall")

    assert injected(request) == []
  end

  defp checkpoint(c) do
    call =
      Scripted.tool_call("save", "agent_memory", %{
        "action" => "record",
        "lifetime" => "session",
        "key" => c.key,
        "excerpt" => c.original
      })

    {session, _} =
      open(c, [call] ++ answers(4) ++ [Scripted.complete(c.summary)], extensions: [local()])

    entry = say(session, c.original)
    assert {:ok, [%{"entry_id" => id}]} = Memory.recall(grant(session), [c.key])
    assert id == entry.id
    assert cut(session) == c.summary
    assert Session.summarized_entry_ids(session, [id]) == [id]
    {session, entry}
  end

  test "a projected draft preserves the authored trigger for certified read-only memory", c do
    {session, _} = checkpoint(c)
    GenServer.stop(session)
    {Continuity, opts} = local()
    readonly = Keyword.put(opts, :agent_memory, mode: :session, access: :read_only)
    extensions = [Planning, Workflow, {Continuity, readonly}]
    {session, provider} = open(c, answers(1), extensions: extensions, resume: c.id)
    assert {:ok, _} = Workflow.enter(session, "planning", %{"discovery" => true})
    assert {:ok, _} = Planning.new(session, [%{"title" => "Check data", "status" => "pending"}])
    prompt = say(session, "Which format for job 17?")
    receipt = verified(session)
    assert receipt["trigger_id"] == prompt.id
    assert receipt["reason"] == "active_task"
    assert receipt["delivered"]
    assert [request] = Scripted.requests(provider)
    assert [quote] = injected(request)
    assert quote =~ c.original
    assert Enum.any?(request.tools, &(Lemieux.Tool.name(&1) == "agent_memory"))

    assert Enum.any?(
             request.entries,
             &(&1.meta["synthetic"] && &1.payload["text"] =~ "Check data")
           )

    GenServer.stop(session)
  end

  test "one task-specific checkpoint survives tool capture, a cut and a restart", c do
    {session, _} = checkpoint(c)
    GenServer.stop(session)
    {session, provider} = open(c, answers(4), extensions: [local()], resume: c.id)

    for query <- [
          c.unrelated,
          "Show live statistics for job 17",
          "Which format for job 17?",
          "Continue the previous task"
        ] do
      say(session, query)
    end

    [other, stats, related, continuation] = Scripted.requests(provider)

    for request <- [other, stats] do
      assert_unqualified(session, request)
      refute input(request) =~ c.original
    end

    for request <- [related, continuation] do
      assert [quote] = injected(request)
      assert quote =~ c.original
      refute request.system =~ c.original
      [%{id: entry_id} | _] = request.entries

      assert {:ok,
              %{"delivered" => true, "reason" => "active_task", "context_entry_id" => ^entry_id}} =
               Memory.receipt(session, request.context.request_id, "continuity.recall")
    end
  end

  test "a withdrawal also retires text repeated in the saved summary and in the next cut", c do
    {session, entry} = checkpoint(c)
    assert :ok = withdraw(c, session, entry)
    GenServer.stop(session)

    {session, provider} =
      open(c, answers(4) ++ [Scripted.complete("Clear.")], extensions: [local()], resume: c.id)

    [withdrawn] = requests_after(session, provider, "Which format for job 17?")
    assert_unqualified(session, withdrawn)
    assert cut(session) == "Clear."
    for request <- Scripted.requests(provider), do: refute(input(request) =~ c.original)
  end

  test "ambiguous continuations, changes and mixed tasks cannot replay a decision", c do
    {session, provider} =
      open(c, answers(5) ++ [Scripted.complete("done")] ++ answers(3), extensions: [local()])

    record(c, session, say(session, c.original))
    other = %{c | key: "job.22.format", original: "For job 22 use plum"}
    record(other, session, say(session, other.original))
    cut(session)

    for query <- [
          "Continue",
          "Change the format of job 17",
          "Which format for job 17 and job 22?"
        ] do
      say(session, query)
    end

    for request <- Enum.take(Scripted.requests(provider), -3),
        do: assert_unqualified(session, request)
  end

  test "earlier/3 authorizes summarized same-session decisions without per-pin Session calls",
       c do
    {session, _} = open(c, answers(4) ++ [Scripted.complete(c.summary)] ++ answers(1))
    summarized = say(session, c.original)
    assert cut(session) == c.summary
    unsummarized = say(session, "Later unsummarized note")

    server = start_supervised!({Local, scope: c.scope})

    grant = episode_grant(server, c.scope, "v1")

    ctx = %{session: session, session_id: c.id, local_checkpoints: true}
    restricted = EpisodeReader.earlier(grant, ctx)
    visible = EpisodeReader.earlier(grant, ctx, MapSet.new([unsummarized.id]))
    non_local = EpisodeReader.earlier(grant, %{session: session, session_id: c.id})
    GenServer.stop(session)

    pin = fn sid, event, eid -> %{"session_id" => sid, "event" => event, "entry_id" => eid} end

    assert restricted.authorize.(:read, pin.(c.id, "decision", summarized.id)) == :allow
    assert restricted.authorize.(:read, pin.(c.id, "decision", unsummarized.id)) == :deny
    assert restricted.authorize.(:read, pin.(c.id, "dialogue", summarized.id)) == :deny
    assert restricted.authorize.(:read, pin.(c.other_id, "decision", "other")) == :allow
    assert visible.authorize.(:read, pin.(c.id, "decision", unsummarized.id)) == :allow
    assert non_local.authorize.(:read, pin.(c.id, "decision", summarized.id)) == :deny
  end
end
