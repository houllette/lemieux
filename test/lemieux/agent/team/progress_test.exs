defmodule Lemieux.Agent.Team.ProgressTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Agent.Team.Policy
  alias Lemieux.Extensions.Team.Tool
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool.Result
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @wait %{"action" => "wait", "timeout_ms" => 0}
  @status %{"action" => "status"}
  @spawn %{"action" => "spawn", "name" => "reader", "task" => "Investigate"}
  setup {SessionFixtures, :runtime}

  defp start(ctx, script, worker, opts \\ []) do
    providers = %{"researcher" => Scripted.new([worker])}
    {settings, opts} = Keyword.pop(opts, :settings, %{})
    {:ok, policy} = Policy.new(providers: providers, settings: settings)
    tool = %Tool{role: :lead, policy: policy}

    {lead, _} =
      SessionFixtures.start_session(ctx, script, [cwd: ctx.tmp_dir, tools: [tool]] ++ opts)

    {lead, tool}
  end

  defp held, do: Scripted.delayed(:timer.minutes(1), Scripted.complete("late"))

  defp polls(attrs) do
    for i <- 1..4, do: Scripted.tool_call("check-#{i}", "team", attrs)
  end

  test "narrow status preserves progress while the selected member waits for an active slot",
       ctx do
    {lead, tool} = start(ctx, [], held(), settings: %{"max_active" => 1})
    assert {:ok, _} = Tool.run(tool, @spawn, %{session: lead})
    second = Map.merge(@spawn, %{"name" => "queued", "task_id" => "next"})
    assert {:ok, _} = Tool.run(tool, second, %{session: lead})

    for filter <- [%{"name" => "queued"}, %{"task_id" => "next"}] do
      args = Map.merge(@status, filter)
      assert {:ok, result} = Tool.run(tool, args, %{session: lead})

      assert %{"status" => "running", "tasks" => [%{"status" => "queued"}]} =
               result.structured_content

      assert result.metadata["in_progress"]
    end

    assert :ok = Team.pause(lead)
    args = Map.put(@status, "task_id", "next")
    assert {:ok, paused} = Tool.run(tool, args, %{session: lead})
    assert paused.structured_content["status"] == "paused"
    refute paused.metadata["in_progress"]
    assert :ok = Team.stop(lead)
  end

  test "compact checks preserve an active wait even while a paused team drains", ctx do
    {lead, tool} = start(ctx, [], held())
    assert {:ok, _} = Tool.run(tool, @spawn, %{session: lead})

    for lifecycle <- ~w(running paused) do
      if lifecycle == "paused", do: assert(:ok = Team.pause(lead))

      for attrs <- [@wait, @status] do
        assert {:ok, full} = Tool.run(tool, attrs, %{session: lead})
        assert %{"status" => ^lifecycle} = JSON.decode!(full.model_text)
        assert full.metadata["in_progress"]
        limit = byte_size(full.model_text)
        assert {:ok, compact} = Tool.run(tool, attrs, %{session: lead, tool_output_bytes: limit})
        assert is_nil(compact.structured_content)
        assert byte_size(compact.model_text) <= limit

        assert %{"status" => ^lifecycle, "tasks" => [%{"status" => "running"}]} =
                 JSON.decode!(compact.model_text)

        assert byte_size(JSON.encode!(Result.to_map(compact))) <= limit
        assert compact.metadata["in_progress"]
      end
    end

    assert :ok = Team.stop(lead)
  end

  test "four active waits can finish with only a compact receipt", ctx do
    script =
      [Scripted.tool_call("hire", "team", @spawn)] ++
        polls(@wait) ++
        [
          Scripted.tool_call("retire", "team", %{"action" => "cancel", "name" => "reader"}),
          Scripted.complete("Enough")
        ]

    # The summary fits here but its structured_content envelope does not.
    {lead, _} = start(ctx, script, held(), tool_output_bytes: 420)
    assert {:ok, result} = Session.await(lead, "Check progress")
    assert result.stop_reason == :stop
    assert result.text == "Enough"

    checks =
      for %{type: :tool_result, payload: %{"call_id" => "check-" <> _} = p} <- result.entries,
          do: p

    assert length(checks) == 4

    for check <- checks do
      assert %{"timed_out" => true, "partial" => true} = JSON.decode!(check["output"])
      assert is_nil(check["structured_content"])
      assert check["metadata"]["in_progress"]
    end

    assert :ok = Team.stop(lead)
  end

  test "a live team with no work cannot exempt repeated checks from the guard", ctx do
    for attrs <- [@wait, @status] do
      {lead, tool} =
        start(ctx, polls(attrs) ++ [Scripted.complete("too late")], Scripted.complete("done"))

      assert {:ok, _} = Tool.run(tool, @spawn, %{session: lead})
      assert {:ok, %{"timed_out" => false}} = Team.command(lead, %{"action" => "wait"})
      assert {:ok, full} = Tool.run(tool, attrs, %{session: lead})
      assert %{"status" => "idle"} = full.structured_content
      limit = byte_size(full.model_text)
      assert {:ok, compact} = Tool.run(tool, attrs, %{session: lead, tool_output_bytes: limit})
      refute compact.metadata["in_progress"]
      assert {:ok, server} = Team.lookup(ctx.runtime, Session.id(lead))
      monitor = Process.monitor(server)
      assert {:ok, result} = Session.await(lead, "Check progress")
      assert result.stop_reason == :no_progress
      assert_receive {:DOWN, ^monitor, :process, ^server, :normal}
    end
  end

  test "members and independent reviewers cannot count polling themselves as work", ctx do
    for profile <- ~w(researcher reviewer) do
      check_polling(ctx, profile)
    end
  end

  defp check_polling(ctx, profile) do
    script = polls(@status) ++ [Scripted.complete("too late")]
    {lead, provider} = SessionFixtures.start_session(ctx, script, cwd: ctx.tmp_dir)
    assert {:ok, _} = Team.command(lead, Map.put(@spawn, "profile", profile))
    assert {:ok, %{"members" => [member]}} = Team.command(lead, %{"action" => "wait"})
    assert member["usage"]["requests"] == 3
    assert member["status"] == "failed"
    assert member["result"] =~ "no_progress"
    assert [_, following, _] = Scripted.requests(provider)
    receipt = Enum.find(following.entries, &(&1.type == :tool_result))

    assert %{"team_status" => "running", "tasks" => [%{"status" => "running"}]} =
             JSON.decode!(receipt.payload["output"])

    assert :ok = Team.stop(lead)
  end
end
