defmodule Lemieux.DelegatedUsageTest do
  use ExUnit.Case, async: true

  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias LemieuxTest.SessionFixtures
  alias LemieuxTest.SubagentFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  defp primed_parent(context, script) do
    session = SessionFixtures.parent(context, Scripted.new(script))
    SessionFixtures.begin_turn(session, "measure this")
    SessionFixtures.await_stop(session)
    session
  end

  test "snapshot separates direct and delegated usage and reports the inclusive total", context do
    direct = %{
      "input_tokens" => 10,
      "output_tokens" => 2,
      "cache_read_tokens" => 3,
      "cache_write_tokens" => 1,
      "cost_usd" => 0.01
    }

    session = primed_parent(context, [Scripted.complete("done", usage: direct)])
    SubagentFixtures.last_context(Session.id(session))

    delegated = %{
      "input_tokens" => 20,
      "output_tokens" => 4,
      "cache_read_tokens" => 5,
      "cache_write_tokens" => 0,
      "cost_usd" => 0.02
    }

    assert {:ok, _entry} =
             Session.append_subagent_entry(session, :subagent_result, %{
               "child_id" => "child-1",
               "usage" => delegated
             })

    snapshot = Session.snapshot(session)

    assert snapshot.usage.direct["input_tokens"] == 10
    assert snapshot.usage.delegated == delegated
    assert snapshot.usage.total["input_tokens"] == 30
    assert_in_delta snapshot.usage.total["cost_usd"], 0.03, 0.000_001
    assert_in_delta snapshot.inclusive_spent_usd, 0.03, 0.000_001
    assert_in_delta snapshot.spent_usd, 0.01, 0.000_001

    # The same tokens reach the context's own accounting, kept apart from the
    # position: a child's transcript is never in the parent's next request.
    assert snapshot.context.delegated == %{input: 20, output: 4, cached: 5, cache_write: 0}
    assert snapshot.context.tokens == 16

    # A child's envelope is the durable record of what it was billed, so a
    # front end has to be told the position changed when one lands. It was
    # not, which is how a delegation's tokens ended up on the transcript and
    # on nobody's screen.
    assert_receive {:lemieux, _id, {:context, published}}
    assert published.delegated == snapshot.context.delegated
  end

  test "cancelling a turn publishes the position it stopped at", context do
    owner = self()

    session =
      primed_parent(context, [
        Scripted.complete("done", usage: %{"input_tokens" => 7}),
        fn _ ->
          send(owner, :second_request)
          Scripted.delayed(60_000, Scripted.complete("too late"))
        end
      ])

    # A delegation that was cancelled still writes its envelope, and the
    # cancel itself has to publish the position like every other ending does
    # — otherwise a status line keeps whatever the live stream left it with,
    # which after a cancellation is nothing at all.
    assert {:ok, _entry} =
             Session.append_subagent_entry(session, :subagent_result, %{
               "child_id" => "child-1",
               "status" => "cancelled",
               "usage" => %{"input_tokens" => 9_000, "output_tokens" => 20}
             })

    id = SessionFixtures.begin_turn(session, "and this")
    assert_receive :second_request
    # The append itself publishes these totals. Only a fresh event after
    # cancellation can show that the subscriber received the final position.
    SubagentFixtures.last_context(id)
    SessionFixtures.cancel_turn(session, id)

    assert published = SubagentFixtures.last_context(id)
    assert Lemieux.Context.delegated_tokens(published) == 9_020
  end

  test "unknown delegated pricing keeps inclusive cost unknown", context do
    direct = %{"input_tokens" => 1, "output_tokens" => 1, "cost_usd" => 0.01}
    session = primed_parent(context, [Scripted.complete("done", usage: direct)])

    assert {:ok, _entry} =
             Session.append_subagent_entry(session, :subagent_result, %{
               "child_id" => "child-1",
               "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "cost_usd" => nil}
             })

    assert Session.snapshot(session).inclusive_spent_usd == nil
  end
end
