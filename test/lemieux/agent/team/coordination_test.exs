defmodule Lemieux.Agent.Team.CoordinationTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Agent.Team.Board
  alias Lemieux.Clock.Manual
  alias Lemieux.Entry
  alias Lemieux.Extensions.Team, as: Teams
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Request
  alias Lemieux.Session
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  test "a full team completes a 32-task dependency graph within its slots and shared meter",
       ctx do
    # Each phase needs all six prior reports. In the three middle phases
    # each specialist also sends one finding to its neighbour. The last
    # phase puts the two remaining assignments in the same sessions.
    jobs = for phase <- 1..6, i <- 1..phase_size(phase), do: {phase, i}
    peers = Map.new(1..6, fn i -> {"peer#{i}", peer_script(i, jobs)} end)

    script =
      Enum.map(jobs, &assignment/1) ++
        [
          team("overflow", "assign", %{"name" => "peer1", "task" => "Over the limit"}),
          team("wait", "wait")
        ] ++ List.duplicate(Scripted.complete("Done"), 6)

    {lead, model, peers} = start(ctx, script, peers, %{"max_tasks" => 32})
    run = Task.async(fn -> Session.await(lead, "Complete the analysis") end)

    for _ <- 1..2 do
      batch =
        for _ <- 1..3 do
          assert_receive {:waiting, :first, pid}
          pid
        end

      assert {:ok, %{"members" => members}} = Team.roster(lead)
      assert Enum.count(members, &(&1["status"] == "running")) == 3
      Enum.each(batch, &send(&1, :continue))
    end

    assert {:ok, %{stop_reason: :stop}} = Task.await(run, :infinity)
    assert {:ok, roster} = Team.roster(lead)
    assert %{"reported" => 32} == Enum.frequencies_by(roster["tasks"], & &1["status"])
    assert %{"idle" => 6} == Enum.frequencies_by(roster["members"], & &1["status"])
    assert roster["peer_messages"] == %{"sent" => 18, "delivered" => 18}

    for i <- 1..6 do
      recipient = peers["peer#{rem(i, 6) + 1}"]
      assert delivered(recipient) == for(phase <- 2..4, do: "Evidence #{phase}.#{i}")
    end

    reports = for {phase, i} <- jobs, do: "Report #{phase}.#{i}"
    assert Enum.sort(delivered(model)) == Enum.sort(reports)
    requests = Scripted.requests(model)
    assert result(List.last(requests), "overflow")["output"] =~ "task_limit"
    assert Session.budget(lead).job.requests == length(requests) + 32 + 18
    stop(ctx, lead)
  end

  defp phase_size(6), do: 2
  defp phase_size(_), do: 6

  defp delivered(model) do
    for request <- Scripted.requests(model), mail <- inbox(request), do: mail["text"]
  end

  defp assignment({phase, i}) do
    name = "peer#{i}"
    id = "step#{phase}-#{i}"
    job = %{"task_id" => id, "name" => name, "task" => "Review #{phase}.#{i}"}

    if phase == 1 do
      team(id, "spawn", Map.put(job, "profile", name))
    else
      dependencies = for n <- 1..6, do: "step#{phase - 1}-#{n}"
      team(id, "assign", Map.put(job, "dependencies", dependencies))
    end
  end

  defp peer_script(i, jobs) do
    jobs
    |> Enum.filter(&(elem(&1, 1) == i))
    |> Enum.flat_map(fn {phase, _} ->
      report = Scripted.complete("Report #{phase}.#{i}")

      cond do
        phase == 1 ->
          [hold(:first, report)]

        phase in 2..4 ->
          message = %{
            "kind" => "evidence",
            "to" => "peer#{rem(i, 6) + 1}",
            "text" => "Evidence #{phase}.#{i}"
          }

          [team("post#{phase}", "message", message), report]

        true ->
          [report]
      end
    end)
  end

  test "an operator stopping the final worker sends a pending draft back exactly once", ctx do
    script = [hire("reader"), Scripted.complete("draft"), Scripted.complete("partial coverage")]
    peer = [hold(:busy, Scripted.complete("too late"))]
    {lead, model, _} = start(ctx, script, %{"reader" => peer})
    id = SessionFixtures.begin_turn(lead, "Check this claim")
    assert_receive {:waiting, :busy, worker}

    assert_receive {:lemieux, ^id,
                    {:entry,
                     %Entry{type: :assistant, payload: %{"content" => [%{"text" => "draft"}]}}}}

    assert {:ok, %{"members" => [%{"session_id" => member}]}} = Team.roster(lead)
    ref = Process.monitor(worker)
    assert :ok = Team.cancel_member(lead, "reader", member)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert_receive {:DOWN, ^ref, :process, ^worker, _reason}
    assert [_, _, revision] = Scripted.requests(model)

    assert Enum.any?(revision.entries, fn entry ->
             entry.type == :user and entry.payload["stop_hook"] == true and
               entry.payload["text"] =~ "operator stopped reader" and
               entry.payload["text"] =~ "Do not restart"
           end)

    assert {:ok, %{"tasks" => [%{"status" => "cancelled"}]}} = Team.roster(lead)
    stop(ctx, lead)
  end

  test "the lead's own cancellation is already visible in its tool response", ctx do
    script = [
      hire("reader"),
      team("withdraw", "cancel", %{"name" => "reader"}),
      Scripted.complete("done")
    ]

    peer = [hold(:busy, Scripted.complete("too late"))]
    {lead, model, _} = start(ctx, script, %{"reader" => peer})
    assert :stop = SessionFixtures.prompt_and_wait(lead, "Decide if more work is needed")
    assert [_, _, final] = Scripted.requests(model)
    assert result(final, "withdraw")["structured_content"]["status"] == "cancelled"
    stop(ctx, lead)
  end

  test "an active worker reads new guidance on its next turn and the lead revisits its draft",
       ctx do
    peer = [hold(:reading, team("check", "status")), Scripted.complete("verified on disk")]

    script = [
      hire("reader"),
      Scripted.complete("first draft"),
      Scripted.complete("final synthesis")
    ]

    {lead, provider, peers} = start(ctx, script, %{"reader" => peer})
    id = SessionFixtures.begin_turn(lead, "Investigate and summarize")
    assert_receive {:waiting, :reading, worker}

    assert_receive {:lemieux, ^id,
                    {:entry,
                     %Entry{
                       type: :assistant,
                       payload: %{"content" => [%{"text" => "first draft"}]}
                     }}}

    assert {:ok, %{"members" => [%{"status" => "running", "session_id" => session_id}]}} =
             Team.roster(lead)

    assert :ok = Team.message(lead, "reader", "Check the fixture on disk", session_id)
    send(worker, :continue)
    assert_receive {:lemieux, ^id, {:finished, :stop}}

    assert [prior, checked] = Scripted.requests(peers["reader"])
    assert inbox(prior) == []

    assert [
             %{
               "from" => "lead",
               "to" => "reader",
               "kind" => "handoff",
               "text" => "Check the fixture on disk"
             }
           ] =
             inbox(checked)

    assert [_, draft, final] = Scripted.requests(provider)
    assert inbox(draft) == []

    assert [
             %{
               "from" => "reader",
               "to" => "lead",
               "kind" => "result",
               "text" => "verified on disk"
             }
           ] =
             inbox(final)

    assert Enum.any?(final.entries, &(&1.type == :user and &1.payload["stop_hook"] == true))
    assert {:ok, %{"tasks" => [%{"status" => "reported"}], "id" => run}} = Team.snapshot(lead)
    board = Board.restore(id, run, Session.snapshot(lead).entries)
    assert Board.pending(board, "reader") == []
    assert Board.pending(board, "lead") == []
    stop(ctx, lead)
  end

  @tag capture_log: true
  test "denied and crashed assignment hooks release their slots and the lead's stop hook", ctx do
    test = self()

    policy = fn
      "Collect evidence as denied", _ ->
        send(test, {:checking, self()})

        receive do
          :reject -> {:deny, "private policy text"}
        after
          :timer.minutes(1) -> :allow
        end

      "Collect evidence as crashed", _ ->
        raise "private failure text"

      _, _ ->
        :allow
    end

    script = [
      hire("denied"),
      hire("crashed"),
      hire("reader"),
      Scripted.complete("draft"),
      Scripted.complete("only reader could proceed")
    ]

    peers = %{"denied" => [], "crashed" => [], "reader" => [Scripted.complete("verified")]}

    {lead, provider, providers} =
      start(ctx, script, peers, %{"max_active" => 1}, user_prompt: policy)

    id = SessionFixtures.begin_turn(lead, "Collect the permitted evidence")
    assert_receive {:checking, hook}

    assert_receive {:lemieux, ^id,
                    {:entry,
                     %Entry{type: :assistant, payload: %{"content" => [%{"text" => "draft"}]}}}}

    assert {:ok, %{"tasks" => tasks}} = Team.roster(lead)
    assert Enum.map(tasks, & &1["status"]) == ~w(running queued queued)
    send(hook, :reject)
    assert_receive {:lemieux, ^id, {:finished, :stop}}

    assert [] == Scripted.requests(providers["denied"])
    assert [] == Scripted.requests(providers["crashed"])
    assert [_] = Scripted.requests(providers["reader"])
    assert {:ok, %{"tasks" => tasks}} = Team.roster(lead)
    assert Enum.map(tasks, & &1["status"]) == ~w(failed failed reported)

    reports = provider |> Scripted.requests() |> List.last() |> inbox()
    assert Enum.map(reports, & &1["kind"]) == ~w(blocked blocked result)
    refute JSON.encode!(reports) =~ "private"
    stop(ctx, lead)
  end

  test "only a directed request wakes an idle member and a later assignment drains capped mail",
       ctx do
    peer = Enum.map(["initial", "answered", "followed up"], &Scripted.complete/1)

    script = [
      hire("reader"),
      team("ready", "wait"),
      Scripted.complete("noted"),
      team("new", "assign", %{"name" => "reader", "task" => "Revisit after feedback"}),
      team("settled", "wait"),
      Scripted.complete("updated")
    ]

    {lead, provider, peers} = start(ctx, script, %{"reader" => peer}, %{"max_wakes" => 1})
    assert :stop = SessionFixtures.prompt_and_wait(lead, "Investigate")
    assert {:ok, %{"members" => [%{"session_id" => session_id}]}} = Team.roster(lead)

    broadcast = %{
      "action" => "message",
      "topic" => "team",
      "kind" => "question",
      "text" => "Any updates?"
    }

    note = %{"action" => "message", "to" => "reader", "kind" => "evidence", "text" => "See docs"}
    assert {:ok, _} = Team.command(lead, broadcast)
    assert {:ok, _} = Team.command(lead, note)
    assert_idle(lead, 1)
    assert :ok = Team.message(lead, "reader", "Check the docs", session_id)
    assert_idle(lead, 2)
    assert :ok = Team.message(lead, "reader", "One more question", session_id)
    assert_idle(lead, 2)
    assert [_, response] = Scripted.requests(peers["reader"])

    assert Enum.map(inbox(response), & &1["text"]) == [
             "Any updates?",
             "See docs",
             "Check the docs"
           ]

    assert :stop = SessionFixtures.prompt_and_wait(lead, "Delegate a second review")
    assert [_, _, follow_up] = Scripted.requests(peers["reader"])
    assert [%{"text" => "One more question"}] = inbox(follow_up)
    assert follow_up.context.agent_id == session_id
    assert follow_up.context.session_id == Session.id(lead)
    assert_idle(lead, 3)
    # A fast member can report before or during the wait tool turn.
    assert [_, waiting, first, second, again, last] = Scripted.requests(provider)
    assert [%{"text" => "initial"}] = inbox(waiting) ++ inbox(first)
    assert [%{"text" => "answered"}] = inbox(second)
    assert [%{"text" => "followed up"}] = inbox(again) ++ inbox(last)
    stop(ctx, lead)
  end

  test "a retained specialist can answer twelve handoffs and continue beyond 32 tasks", ctx do
    script = [hire("reader"), team("ready", "wait"), Scripted.complete("noted")]
    peer = for n <- 1..34, do: Scripted.complete("Report #{n}")
    {lead, _, peers} = start(ctx, script, %{"reader" => peer})
    assert :stop = SessionFixtures.prompt_and_wait(lead, "Review")
    assert {:ok, %{"members" => [%{"session_id" => member}]}} = Team.roster(lead)

    for n <- 1..12 do
      assert :ok = Team.message(lead, "reader", "Handoff #{n}")
      assert_idle(lead, n + 1)
    end

    assert :ok = Team.message(lead, "reader", "Wait for the next assignment")
    assert_idle(lead, 13)

    for n <- 14..34 do
      assignment = %{"action" => "assign", "name" => "reader", "task" => "Review #{n}"}
      assert {:ok, _} = Team.command(lead, assignment)
    end

    assert_idle(lead, 34)
    requests = Scripted.requests(peers["reader"])
    assert length(requests) == 34
    assert [%{"text" => "Wait for the next assignment"}] = inbox(Enum.at(requests, 13))
    assert Enum.all?(requests, &(&1.context.agent_id == member))
    stop(ctx, lead)
    assert {:ok, %{"tasks" => tasks}} = Team.roster(lead)
    assert length(tasks) == 34
  end

  test "one wake reaches a handoff behind a full page without reporting a premature answer",
       ctx do
    script = [hire("reader"), team("ready", "wait"), Scripted.complete("noted")]
    peer = Enum.map(["initial", "only saw broadcasts", "read the handoff"], &Scripted.complete/1)
    {lead, _, peers} = start(ctx, script, %{"reader" => peer}, %{"max_wakes" => 1})
    assert :stop = SessionFixtures.prompt_and_wait(lead, "Investigate")

    for n <- 1..8 do
      assert {:ok, _} =
               Team.command(lead, %{
                 "action" => "message",
                 "topic" => "team",
                 "text" => "update #{n}"
               })
    end

    assert_idle(lead, 1)
    assert :ok = Team.message(lead, "reader", "Please verify")
    assert_idle(lead, 2)
    assert [_, partial, full] = Scripted.requests(peers["reader"])
    assert Enum.map(inbox(partial), & &1["text"]) == Enum.map(1..8, &"update #{&1}")
    assert [%{"kind" => "handoff", "text" => "Please verify"}] = inbox(full)
    assert Enum.any?(full.entries, &(&1.type == :user and &1.payload["stop_hook"] == true))
    assert {:ok, %{"messages" => messages}} = Team.snapshot(lead, %{"member" => "reader"})

    assert for(m <- messages, m["kind"] == "result", do: m["text"]) == [
             "initial",
             "read the handoff"
           ]

    stop(ctx, lead)
  end

  test "peers subscribe selectively and ask a recipient directly without exposing the DM", ctx do
    scripts = %{
      "listener" => [
        team("api", "subscribe", %{"topic" => "api"}),
        team("mute", "unsubscribe", %{"topic" => "team"}),
        Scripted.complete("listening"),
        Scripted.complete("confirmed")
      ],
      "observer" => [
        Scripted.complete("waiting"),
        team("history", "board", %{"topic" => "api"}),
        Scripted.complete("checked the history")
      ],
      "author" => [
        team("public", "message", %{"topic" => "api", "text" => "units are ms"}),
        team("broadcast", "message", %{"topic" => "team", "text" => "API available"}),
        team("private", "message", %{
          "to" => "listener",
          "text" => "verify timeout conversion",
          "kind" => "question"
        }),
        Scripted.complete("published")
      ]
    }

    script = [
      hire("listener"),
      hire("observer"),
      team("ready", "wait"),
      hire("author"),
      team("posted", "wait"),
      team("check", "assign", %{"name" => "observer", "task" => "Look up the API decision"}),
      team("done", "wait"),
      Scripted.complete("synthesis")
    ]

    {lead, provider, peers} = start(ctx, script, scripts)
    assert :stop = SessionFixtures.prompt_and_wait(lead, "Review the API contract")
    assert [_, _, _, reply] = Scripted.requests(peers["listener"])

    assert [
             %{"topic" => "api", "text" => "units are ms"} = update,
             %{"to" => "listener", "from" => "author", "kind" => "question"} = question
           ] = inbox(reply)

    assert [_, notified, history] = Scripted.requests(peers["observer"])
    assert [%{"topic" => "team", "text" => "API available"}] = inbox(notified)
    assert inbox(history) == []
    assert result(history, "history")["structured_content"]["messages"] == [update]
    refute JSON.encode!(Request.input(history)) =~ question["text"]

    refute Enum.any?(
             Scripted.requests(provider),
             &(JSON.encode!(Request.input(&1)) =~ question["text"])
           )

    assert {:ok, %{"messages" => messages}} = Team.snapshot(lead, %{"member" => "listener"})
    assert question in messages
    assert Enum.any?(messages, &(&1["text"] == "confirmed" and &1["kind"] == "result"))

    assert {:ok, %{"peer_messages" => %{"sent" => 1, "delivered" => 1}}} =
             Team.command(lead, %{"action" => "status"})

    stop(ctx, lead)
  end

  test "an independent reviewer has private history with the lead and cannot exchange peer findings",
       ctx do
    scripts = %{
      "reviewer" => [
        Scripted.complete("baseline"),
        team("scope", "status"),
        team("received", "inbox"),
        team("denied", "message", %{"to" => "author", "text" => "compare conclusions"}),
        team("report", "message", %{
          "to" => "lead",
          "text" => "check the null case",
          "kind" => "evidence"
        }),
        team("sent", "outbox"),
        Scripted.complete("review done")
      ],
      "author" => [
        team("publish", "message", %{"topic" => "team", "text" => "tentative conclusion"}),
        team("influence", "message", %{"to" => "reviewer", "text" => "copy my finding"}),
        Scripted.complete("author finished")
      ]
    }

    script = [
      hire("reviewer"),
      team("baseline", "wait"),
      hire("author"),
      team("published", "wait"),
      team("review", "message", %{
        "to" => "reviewer",
        "kind" => "question",
        "text" => "Any missing checks?"
      }),
      team("done", "wait"),
      Scripted.complete("synthesis")
    ]

    {lead, _, peers} = start(ctx, script, scripts)
    assert :stop = SessionFixtures.prompt_and_wait(lead, "Obtain independent assessments")
    assert [_, _, author] = Scripted.requests(peers["author"])
    assert result(author, "influence")["output"] =~ "independent_review"
    assert [_, review, scope, history, denied, _, sent] = Scripted.requests(peers["reviewer"])
    assert [%{"from" => "lead", "text" => "Any missing checks?"} = question] = inbox(review)
    status = result(scope, "scope")["structured_content"]
    assert [%{"name" => "reviewer"}] = status["members"]
    assert Enum.map(status["tasks"], & &1["owner"]) == ["reviewer", "reviewer"]
    assert result(history, "received")["structured_content"]["messages"] == [question]
    assert result(denied, "denied")["output"] =~ "independent_review"
    outbox = result(sent, "sent")["structured_content"]["messages"]
    assert Enum.map(outbox, & &1["text"]) == ["baseline", "check the null case"]
    assert Enum.all?(outbox, &(&1["to"] == "lead"))
    refute JSON.encode!(Request.input(sent)) =~ "tentative conclusion"
    stop(ctx, lead)
  end

  test "two live peers racing to claim one offer run exactly one follow-up assignment", ctx do
    scripts =
      Map.new(~w(blue red), fn name ->
        turns = [
          hold({name, :ready}, team("refresh", "status")),
          hold({name, :bid}, team("claim", "claim", %{"task_id" => "shared"})),
          Scripted.complete("finished initial work"),
          Scripted.complete("completed shared assignment")
        ]

        {name, turns}
      end)

    script = [
      hire("blue"),
      hire("red"),
      team("offer", "offer", %{"task_id" => "shared", "task" => "Check the shared fixture"}),
      team("settle", "wait"),
      Scripted.complete("synthesis")
    ]

    {lead, _, peers} = start(ctx, script, scripts, %{"mode" => "swarm"})
    id = SessionFixtures.begin_turn(lead, "Form a swarm")

    assert_receive {:lemieux, ^id,
                    {:entry,
                     %Entry{
                       type: :tool_result,
                       payload: %{"call_id" => "offer", "error" => false}
                     }}}

    release_both(:ready)
    release_both(:bid)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert {:ok, %{"tasks" => tasks, "messages" => messages}} = Team.snapshot(lead)
    assert [_, _, %{"id" => "shared", "owner" => winner, "status" => "reported"}] = tasks
    assert winner in ~w(blue red)
    [loser] = ~w(blue red) -- [winner]
    assert [_, winning_bid, won, assignment] = Scripted.requests(peers[winner])
    assert [_, losing_bid, lost] = Scripted.requests(peers[loser])

    for bid <- [winning_bid, losing_bid] do
      assert [%{"kind" => "task", "task_id" => "shared", "topic" => "team"}] = inbox(bid)
    end

    assert %{"member" => ^winner, "status" => "queued", "member_status" => "running"} =
             result(won, "claim")["structured_content"]

    assert result(lost, "claim")["error"]
    assert result(lost, "claim")["output"] =~ "already_claimed"
    assert JSON.encode!(Request.input(assignment)) =~ "Check the shared fixture"
    reports = Enum.filter(messages, &(&1["kind"] == "result" and &1["task_id"] == "shared"))
    assert [%{"from" => ^winner, "text" => "completed shared assignment"}] = reports
    stop(ctx, lead)
  end

  test "a late joiner receives open offers and the lead revisits an unclaimed offer once", ctx do
    script = [
      team("offer", "offer", %{"task_id" => "late", "task" => "Verify the contract"}),
      hire("reader"),
      team("settle", "wait"),
      Scripted.complete("draft"),
      Scripted.complete("unclaimed work remains")
    ]

    peers = %{"reader" => [Scripted.complete("initial report")]}
    {lead, provider, peers} = start(ctx, script, peers, %{"mode" => "swarm"})
    assert :stop = SessionFixtures.prompt_and_wait(lead, "Form a swarm")
    assert [first] = Scripted.requests(peers["reader"])
    assert JSON.encode!(Request.input(first)) =~ "Verify the contract"
    assert [_, _, _, _, final] = Scripted.requests(provider)

    assert Enum.any?(final.entries, fn entry ->
             entry.payload["stop_hook"] == true and entry.payload["text"] =~ "late"
           end)

    stop(ctx, lead)
  end

  test "losing a coordinator cannot pass a draft as a complete answer or loop on the next turn",
       ctx do
    peer = [hold(:active, Scripted.complete("undelivered"))]

    script = [
      hire("reader"),
      hold(:draft, Scripted.complete("premature")),
      Scripted.complete("work interrupted"),
      Scripted.complete("next conversation")
    ]

    {lead, provider, _} = start(ctx, script, %{"reader" => peer})
    id = SessionFixtures.begin_turn(lead, "Investigate")
    assert_receive {:waiting, :active, _}
    assert_receive {:waiting, :draft, draft}
    assert {:ok, pid} = Team.lookup(ctx.runtime, id)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    send(draft, :continue)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert [_, _, final] = Scripted.requests(provider)

    assert Enum.any?(final.entries, fn entry ->
             entry.payload["stop_hook"] == true and entry.payload["text"] =~ "interrupted"
           end)

    assert :stop = SessionFixtures.prompt_and_wait(lead, "Start something else")
    assert length(Scripted.requests(provider)) == 4
  end

  test "losing a coordinator after a report arrives still sends the lead to its unread inbox",
       ctx do
    peer = [hold(:active, Scripted.complete("new evidence"))]

    script = [
      hire("reader"),
      hold(:draft, Scripted.complete("premature")),
      team("recover", "inbox"),
      Scripted.complete("recovered the evidence"),
      Scripted.complete("next conversation")
    ]

    {lead, provider, _} = start(ctx, script, %{"reader" => peer})
    id = SessionFixtures.begin_turn(lead, "Investigate")
    assert_receive {:waiting, :active, worker}
    assert_receive {:waiting, :draft, draft}
    send(worker, :continue)
    assert_idle(lead, 1)

    assert {:ok, pid} = Team.lookup(ctx.runtime, id)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    send(draft, :continue)
    assert_receive {:lemieux, ^id, {:finished, :stop}}

    assert [_, _, retry, final] = Scripted.requests(provider)

    assert Enum.any?(retry.entries, fn entry ->
             entry.payload["stop_hook"] == true and entry.payload["text"] =~ "inbox"
           end)

    assert [%{"text" => "new evidence"}] =
             result(final, "recover")["structured_content"]["messages"]

    assert :stop = SessionFixtures.prompt_and_wait(lead, "Start something else")
    assert length(Scripted.requests(provider)) == 5
  end

  test "an idle team expiring after all reports were read does not spend another lead turn",
       ctx do
    clock = start_supervised!(Manual)
    peer = [Scripted.complete("verified")]

    script = [
      hire("reader"),
      team("done", "wait"),
      Scripted.complete("synthesis"),
      Scripted.complete("next conversation"),
      Scripted.complete("unexpected interruption")
    ]

    {lead, provider, _} =
      start(Map.put(ctx, :clock, clock), script, %{"reader" => peer}, %{"timeout_ms" => 50})

    assert :stop = SessionFixtures.prompt_and_wait(lead, "Investigate")
    id = Session.id(lead)
    assert {:ok, pid} = Team.lookup(ctx.runtime, id)
    ref = Process.monitor(pid)
    Manual.advance(clock, 50)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    assert {:ok, %{"status" => "expired"}} = Team.roster(lead)
    assert :stop = SessionFixtures.prompt_and_wait(lead, "Start something else")
    assert length(Scripted.requests(provider)) == 4
  end

  test "expiry while a member is working sends the lead back once", ctx do
    clock = start_supervised!(Manual)
    peer = [hold(:active, Scripted.complete("unreachable"))]

    script = [
      hire("reader"),
      hold(:draft, Scripted.complete("premature")),
      Scripted.complete("work timed out")
    ]

    {lead, provider, _} =
      start(Map.put(ctx, :clock, clock), script, %{"reader" => peer}, %{"timeout_ms" => 50})

    id = SessionFixtures.begin_turn(lead, "Investigate")
    assert_receive {:waiting, :active, _}
    assert_receive {:waiting, :draft, draft}
    assert {:ok, pid} = Team.lookup(ctx.runtime, id)
    ref = Process.monitor(pid)
    Manual.advance(clock, 50)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    send(draft, :continue)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert [_, _, final] = Scripted.requests(provider)

    assert Enum.any?(final.entries, fn entry ->
             entry.payload["stop_hook"] == true and entry.payload["text"] =~ "timed out"
           end)
  end

  defp release_both(phase) do
    assert_receive {:waiting, {"blue", ^phase}, blue}
    assert_receive {:waiting, {"red", ^phase}, red}
    send(blue, :continue)
    send(red, :continue)
  end

  defp result(request, call) do
    assert %Entry{payload: payload} =
             Enum.find(
               request.entries,
               &(&1.type == :tool_result and &1.payload["call_id"] == call)
             )

    payload
  end

  defp assert_idle(lead, count) do
    assert {:ok, %{"timed_out" => false, "members" => [%{"status" => "idle"}], "tasks" => tasks}} =
             Team.command(lead, %{"action" => "wait"})

    assert length(tasks) == count
    assert Enum.all?(tasks, &(&1["status"] == "reported"))
  end

  defp start(ctx, script, scripts, settings \\ %{}, hooks \\ []) do
    providers = Map.new(scripts, fn {name, turns} -> {name, Scripted.new(turns)} end)

    profiles =
      Map.new(scripts, fn {name, _} -> {name, %{"system" => "Investigate as #{name}."}} end)

    opts = [
      providers: providers,
      settings: Map.put(settings, "profiles", profiles),
      clock: ctx[:clock]
    ]

    {:ok, harness} = Harness.assemble(Harness.new(tools: [], hooks: hooks), [{Teams, opts}])

    {session, provider} =
      SessionFixtures.start_session(ctx, script, cwd: ctx.tmp_dir, harness: harness)

    {session, provider, providers}
  end

  defp stop(ctx, lead) do
    assert {:ok, team} = Team.lookup(ctx.runtime, Session.id(lead))
    ref = Process.monitor(team)
    assert :ok = Team.stop(lead)
    assert_receive {:DOWN, ^ref, :process, ^team, :normal}
  end

  defp hire(name) do
    team("hire-" <> name, "spawn", %{
      "name" => name,
      "profile" => name,
      "task" => "Collect evidence as #{name}"
    })
  end

  defp team(id, action, attrs \\ %{}),
    do: Scripted.tool_call(id, "team", Map.put(attrs, "action", action))

  # A blocked provider lets the test release independent sessions at precise
  # boundaries. An unblocked stream would make the test depend on scheduling.
  defp hold(tag, turn) do
    test = self()

    fn _request ->
      send(test, {:waiting, tag, self()})

      receive do
        :continue -> turn
      after
        :timer.minutes(1) -> Scripted.error(:timeout)
      end
    end
  end

  defp inbox(%Request{entries: entries}) do
    for %Entry{type: :user, payload: %{"source" => "team", "text" => text}} <- entries,
        message <- JSON.decode!(List.last(String.split(text, "\n"))),
        do: message
  end
end
