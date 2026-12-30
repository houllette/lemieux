defmodule Lemieux.Agent.Team.EnduranceTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Clock.Manual
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @usage %{"input_tokens" => 8, "output_tokens" => 1, "cost_usd" => 0.0625}
  setup {SessionFixtures, :runtime}

  setup ctx do
    rows = Enum.map_join(1..65, "\n", &"item-#{&1}")
    File.write!(Path.join(ctx.tmp_dir, "index.txt"), rows)
    %{clock: start_supervised!(Manual)}
  end

  defp read_row(n, attempt \\ 1) do
    args = %{"path" => "index.txt", "offset" => n, "limit" => 1}
    Scripted.tool_call("row-#{n}-#{attempt}", "read", args, usage: @usage)
  end

  defp report(text), do: Scripted.complete(text, usage: @usage)

  defp start(ctx, script, settings \\ %{}, opts \\ []) do
    defaults = [cwd: ctx.tmp_dir, clock: ctx.clock, estimated_cost_usd: @usage["cost_usd"]]
    {lead, _} = SessionFixtures.start_session(ctx, script, defaults ++ opts)
    spawn = %{"action" => "spawn", "name" => "reader", "task" => "Check the index"}

    assert {:ok, %{"session_id" => id}} =
             Team.command(lead, spawn, clock: ctx.clock, settings: settings)

    {lead, id}
  end

  defp wait(lead) do
    assert {:ok, %{"timed_out" => false, "members" => [member]}} =
             Team.command(lead, %{"action" => "wait"})

    member
  end

  defp follow_up(lead, task) do
    assert {:ok, _} =
             Team.command(lead, %{"action" => "assign", "name" => "reader", "task" => task})

    wait(lead)
  end

  test "a priced specialist can finish 65 distinct reads and return for a later assignment",
       ctx do
    script = Enum.map(1..65, &read_row/1) ++ [report("Index checked"), report("Confirmed")]
    {lead, id} = start(ctx, script)
    assert %{"status" => "idle", "result" => "Index checked"} = wait(lead)
    assert {:ok, child} = Lemieux.session(ctx.runtime, id)
    assert %{turns_taken: 66} = Session.info(child)

    assert {:ok, snapshot} = Team.inspect_member(lead, "reader", id)
    reads = for %{type: :tool_result, payload: p} <- snapshot.entries, do: p
    assert length(reads) == 65

    for {read, row} <- Enum.with_index(reads, 1) do
      refute read["error"]
      assert Regex.run(~r/item-\d+/, read["output"]) == ["item-#{row}"]
    end

    Manual.advance(ctx.clock, :timer.hours(2))

    assert %{"session_id" => ^id, "result" => "Confirmed", "usage" => %{"requests" => 67}} =
             follow_up(lead, "Confirm the last row")

    assert %{job: %{requests: 67, spent_usd: 4.1875}} = Session.budget(lead)
    assert :ok = Team.stop(lead)
  end

  test "the larger allowance still stops a member repeating the same read", ctx do
    script = Enum.map(1..3, &read_row(1, &1)) ++ [report("over")]
    {lead, _} = start(ctx, script)
    assert %{"status" => "failed", "usage" => %{"requests" => 3}, "result" => reason} = wait(lead)
    assert reason =~ "no_progress"
    assert :ok = Team.stop(lead)
  end

  test "turns reset on assignment while the lifetime request limit keeps counting", ctx do
    script = [read_row(1), report("one"), read_row(2), report("two"), read_row(3), report("over")]
    {lead, id} = start(ctx, script, %{"max_turns" => 2, "max_requests" => 5})
    assert %{"result" => "one"} = wait(lead)
    assert %{"session_id" => ^id, "result" => "two"} = follow_up(lead, "Check row two")
    assert {:ok, child} = Lemieux.session(ctx.runtime, id)
    assert %{turns_taken: 2, max_turns: 2, requests: 4} = Session.info(child)

    assert %{"status" => "failed", "usage" => %{"requests" => 5}, "result" => reason} =
             follow_up(lead, "Check row three")

    assert reason =~ "request limit"
    assert %{job: %{requests: 5}} = Session.budget(lead)
    assert :ok = Team.stop(lead)
  end

  test "the tighter team or profile turn limit stops a productive assignment", ctx do
    for {team, profile} <- [{4, 2}, {2, 4}] do
      settings = %{
        "max_turns" => team,
        "profiles" => %{"researcher" => %{"max_turns" => profile}}
      }

      {lead, _} = start(ctx, [read_row(1), read_row(2), report("over")], settings)

      assert %{"status" => "failed", "usage" => %{"requests" => 2}, "result" => reason} =
               wait(lead)

      assert reason =~ "max_turns"
      assert :ok = Team.stop(lead)
    end
  end

  test "an explicit price ceiling spans assignments and the lead's shorter deadline wins", ctx do
    settings = %{"profiles" => %{"researcher" => %{"max_cost_usd" => 0.125}}}
    script = [read_row(1), report("one"), report("over")]
    {lead, id} = start(ctx, script, settings, deadline_ms: :timer.hours(2))
    assert %{"result" => "one"} = wait(lead)
    assert {:ok, child} = Lemieux.session(ctx.runtime, id)
    assert %{max_cost_usd: 0.125, deadline_ms: 7_200_000} = Session.budget(child)

    assert %{"status" => "failed", "usage" => %{"requests" => 2}, "result" => reason} =
             follow_up(lead, "Check more")

    assert reason =~ "cost limit"
    assert %{job: %{requests: 2, spent_usd: 0.125}} = Session.budget(lead)
    assert :ok = Team.stop(lead)
  end
end
