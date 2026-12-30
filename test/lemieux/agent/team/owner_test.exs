defmodule Lemieux.Agent.Team.OwnerTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Agent.Team.Delivery
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias LemieuxTest.SessionFixtures
  alias LemieuxTest.Sync

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  test "a follow-up queued during host-directed work sees the report without another prompt",
       ctx do
    {lead, provider} =
      SessionFixtures.start_session(ctx, [Scripted.complete("synthesis")],
        cwd: ctx.tmp_dir,
        hooks: Delivery.hooks([])
      )

    worker = launch(lead)
    assert :ok = Session.follow_up(lead, "Use the report")
    assert Session.info(lead).queued_follow_ups == ["Use the report"]
    assert [] = Scripted.requests(provider)

    send(worker, :release)
    SessionFixtures.await_stop(lead)
    assert [request] = Scripted.requests(provider)
    assert Enum.any?(request.entries, &(&1.payload["text"] == "Use the report"))

    assert Enum.any?(request.entries, fn entry ->
             entry.payload["source"] == "team" and entry.payload["text"] =~ "reader evidence"
           end)

    assert Session.info(lead).queued_follow_ups == []
    assert :ok = Team.stop(lead)
  end

  test "detaching the last owner on host shutdown leaves queued input for the host", ctx do
    {lead, provider} = SessionFixtures.start_session(ctx, [Scripted.complete("unreachable")])
    worker = launch(lead)
    ref = Process.monitor(worker)
    assert :ok = Session.follow_up(lead, "Queued before shutdown")
    assert :ok = Team.detach(lead)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}
    assert %{status: :idle, queued_follow_ups: ["Queued before shutdown"]} = Session.info(lead)
    SessionFixtures.stop(ctx, lead)
    assert [] = Scripted.requests(provider)
  end

  test "a lead waiting for its team can finish during detach without draining new input", ctx do
    {lead, provider} =
      SessionFixtures.start_session(ctx, [held(self()), Scripted.complete("unreachable")],
        hooks: Delivery.hooks([])
      )

    id = SessionFixtures.begin_turn(lead, "Initial")
    assert_receive {:held, draft}
    reader = launch(lead)
    ref = Process.monitor(reader)
    assert {:ok, server} = Team.lookup(ctx.runtime, id)
    assert :ok = Session.follow_up(lead, "Queued during the draft")
    Sync.state(server, &(map_size(&1.waiters) > 0), fn -> send(draft, :release) end)
    assert :ok = Team.detach(lead)
    assert_receive {:DOWN, ^ref, :process, ^reader, _}
    SessionFixtures.await_stop(lead)
    assert %{status: :idle, queued_follow_ups: ["Queued during the draft"]} = Session.info(lead)
    SessionFixtures.stop(ctx, lead)
    assert [_] = Scripted.requests(provider)
  end

  test "only loss of the last owner releases pending input and preserves its order", ctx do
    turns = [Scripted.complete("first"), Scripted.complete("second")]
    {session, provider} = SessionFixtures.start_session(ctx, turns)
    owner = Task.async(fn -> receive do: (:finish -> :ok) end)
    assert :ok = Session.register_work_owner(session, "one", self())
    assert :ok = Session.register_work_owner(session, "two", owner.pid)
    assert :ok = Session.follow_up(session, "Earlier")
    assert :ok = Session.follow_up(session, "Later")

    assert :ok = Session.unregister_work_owner(session, "one")
    assert Session.info(session).queued_follow_ups == ["Earlier", "Later"]
    assert [] = Scripted.requests(provider)
    send(owner.pid, :finish)
    assert :ok = Task.await(owner)
    SessionFixtures.await_stop(session)
    SessionFixtures.await_stop(session)
    assert [first, second] = Scripted.requests(provider)
    assert List.last(first.entries).payload["text"] == "Earlier"
    assert List.last(second.entries).payload["text"] == "Later"
    assert Session.info(session).queued_follow_ups == []
  end

  test "the active lead still owns its own follow-up boundary", ctx do
    {lead, provider} =
      SessionFixtures.start_session(ctx, [held(self()), Scripted.complete("answer")])

    SessionFixtures.begin_turn(lead, "Initial")
    assert_receive {:held, worker}
    assert :ok = Session.register_work_owner(lead, "work", self())
    assert :ok = Session.follow_up(lead, "After")
    assert :ok = Session.unregister_work_owner(lead, "work")
    assert Session.info(lead).queued_follow_ups == ["After"]
    send(worker, :release)
    SessionFixtures.await_stop(lead)
    SessionFixtures.await_stop(lead)
    assert [_, follow_up] = Scripted.requests(provider)
    assert List.last(follow_up.entries).payload["text"] == "After"
  end

  test "a late release after parent cancellation cannot revive discarded input", ctx do
    {lead, provider} = SessionFixtures.start_session(ctx, [Scripted.complete("unreachable")])
    assert :ok = Session.register_work_owner(lead, "work", self())
    assert :ok = Session.follow_up(lead, "Abandoned")
    SessionFixtures.cancel_turn(lead, Session.id(lead))
    assert_receive {:parent_cancel, _}
    assert :ok = Session.unregister_work_owner(lead, "work")
    assert %{status: :idle, queued_follow_ups: []} = Session.info(lead)
    assert [] = Scripted.requests(provider)
  end

  defp launch(lead) do
    reader = Scripted.new([held(self())])
    launch = %{"action" => "spawn", "name" => "reader", "task" => "Read"}
    assert {:ok, _} = Team.command(lead, launch, providers: %{"researcher" => reader})
    assert_receive {:held, worker}
    worker
  end

  defp held(test) do
    fn _ ->
      send(test, {:held, self()})

      receive do
        :release -> Scripted.complete("reader evidence")
      after
        :timer.minutes(1) -> raise "provider was not released"
      end
    end
  end
end
