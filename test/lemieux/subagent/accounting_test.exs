defmodule Lemieux.Subagent.AccountingTest do
  @moduledoc """
  What a delegation costs, as the front end watching it is told.

  The coordinator's own aggregate was already inclusive — the lifecycle suite
  asserts a cancelled child's tokens are in it. What was missing was the trip
  from there to a screen: the parent published its position when a prompt
  finished and when it stopped, and never when a child's result envelope
  landed or when somebody cancelled. So a fan-out's tokens sat on the
  transcript, correct and invisible, and cancelling one lost them entirely.

  These run a real group against real child sessions, and assert on the
  `{:context, position}` events a subscriber actually receives.
  """

  use ExUnit.Case, async: true

  import LemieuxTest.SubagentFixtures, only: [answer_body: 1, definition: 2, last_context: 1]

  alias Lemieux.Clock.Manual
  alias Lemieux.Context
  alias Lemieux.Providers.Scripted
  alias Lemieux.Subagent
  alias Lemieux.Subagent.Request
  alias Lemieux.Subagent.Task

  @moduletag :tmp_dir

  setup {LemieuxTest.SessionFixtures, :runtime}

  test "a fan-out that finishes puts its children's tokens on the parent", context do
    parent = start_parent(context)

    {:ok, group} =
      Subagent.spawn_many(parent, [request("scout-a"), request("scout-b")],
        max_cost_usd: 1.0,
        timeout: 5_000,
        providers: %{"scout-a" => answering(), "scout-b" => answering()}
      )

    assert {:ok, _result} = Subagent.await(group, 10_000)

    # Two children at 700 input and 200 output each. The parent asked nothing
    # itself, so its own position stays zero and every token here is
    # delegated — which is the distinction the status line has to keep.
    position = settled()

    assert Context.delegated_tokens(position) == 1_800
    assert Context.cumulative(position) == 1_800
    assert position.tokens == 0
  end

  # The point of the exercise. A cancelled child still writes its envelope, so
  # the tokens it burned are known; before this they were known and unsaid.
  test "a cancelled fan-out's tokens reach the parent too", context do
    parent = start_parent(context)

    # On a manual clock the grace never lapses on its own, so the cancelled
    # child's envelope is always the one it wrote while checkpointing — not,
    # on a busy machine, the one the group writes for it when 200 ms run out.
    {:ok, group} =
      Subagent.spawn_many(parent, [request("scout-a"), request("scout-b")],
        max_cost_usd: 1.0,
        timeout: 5_000,
        cancel_grace_ms: 200,
        providers: %{"scout-a" => answering(), "scout-b" => slow()},
        clock: Manual.new()
      )

    # The first child has answered and the second has not, which is the shape
    # a person cancels in: something is taking too long and something else
    # has already been paid for.
    assert {:ok, [first, _second]} = Subagent.children(group)
    assert {:ok, %{status: :ok}} = Subagent.await(first, 10_000)
    assert_receive :second_turn

    assert :ok = Subagent.cancel(group, "the operator changed their mind")
    assert {:ok, %{results: [_, %{status: :cancelled}]}} = Subagent.await(group, 10_000)

    position = settled()

    # The cancelled child spent 100 + 20 before waiting on its follow-up.
    assert Context.delegated_tokens(position) == 1_020
    assert Context.cumulative(position) == Context.delegated_tokens(position)
  end

  # A snapshot would hide missed publications. The group receipt follows the
  # child positions from the same sender, so the last one is already queued.
  defp settled do
    assert_receive {:lemieux, id, {:subagent, _, {:group_finished, _}}}
    assert position = last_context(id)
    position
  end

  defp start_parent(context) do
    LemieuxTest.SessionFixtures.parent(context, Scripted.new([Scripted.complete("parent")]))
  end

  defp request(id) do
    definition = definition(id, description: "Investigates the repository", timeout: 5_000)

    Request.new(
      definition,
      Task.new(objective: "investigate #{id}", snapshot: %{"git_commit" => "abc123"})
    )
  end

  defp answering do
    # `estimated_cost_usd` or admission refuses the child before it runs: a
    # cost it cannot estimate is one it cannot hold against the cap.
    Scripted.new(
      [
        Scripted.complete(answer_body("the answer"),
          usage: %{"input_tokens" => 700, "output_tokens" => 200, "cost_usd" => 0.01}
        )
      ],
      estimated_cost_usd: 0.01
    )
  end

  defp slow do
    owner = self()
    usage = %{"input_tokens" => 100, "output_tokens" => 20, "cost_usd" => 0.01}

    Scripted.new(
      [
        Scripted.tool_call("read", "read", %{"path" => "missing.txt"}, usage: usage),
        fn _ ->
          send(owner, :second_turn)
          Scripted.delayed(60_000, Scripted.complete("too late"))
        end
      ],
      estimated_cost_usd: 0.01
    )
  end
end
