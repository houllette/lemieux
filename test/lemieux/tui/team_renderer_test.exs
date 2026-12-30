defmodule Lemieux.TUI.TeamRendererTest do
  use ExUnit.Case, async: true

  alias Lemieux.TUI.{Theme, ToolText}

  defp call(action, fields \\ %{}, name \\ "team"),
    do: %{id: "c", name: name, arguments: Map.put(fields, "action", action)}

  defp receipt(call, result),
    do: ToolText.result(call, %{"output" => JSON.encode!(result)}, Theme.default())

  test "compact receipts describe the work without streaming private messages or session IDs" do
    call = call("spawn", %{"name" => "qa", "task" => "Review traces"})

    assert [{:tool_heading, "c", :team, "Team", "spawn · qa · Review traces"}] =
             ToolText.call(call)

    assert {:output, "qa · running"} =
             receipt(call, %{"member" => "qa", "session_id" => "private", "status" => "running"})

    assert [{:tool_heading, _, :team, _, "message · qa"}] =
             ToolText.call(call("message", %{"to" => "qa", "text" => "not in the heading"}))

    assert [{:tool_heading, _, :team, _, "subscribe · #research"}] =
             ToolText.call(call("subscribe", %{"topic" => "research"}))

    assert {:output, "swarm · 2 members · 1 running · 3 tasks"} =
             receipt(call("wait"), %{
               "mode" => "swarm",
               "members" => [%{"status" => "running"}, %{"status" => "idle"}],
               "tasks" => [%{}, %{}, %{}]
             })

    assert :none = receipt(call("board"), %{"messages" => [%{"text" => "private"}]})

    assert {:output, "Wait timed out · paused · swarm · 1 member · 0 running · 1 task"} =
             receipt(call("wait"), %{
               "timed_out" => true,
               "status" => "paused",
               "mode" => "swarm",
               "members" => [%{"status" => "queued"}],
               "tasks" => [%{}]
             })

    assert {:output, "old output"} =
             ToolText.result(call, %{"output" => "old output"}, Theme.default())

    assert {:output, "stopped"} =
             ToolText.result(call, %{"output" => "stopped", "error" => true}, Theme.default())
  end

  test "writing announces scope and approvals show the exact paths and digests" do
    path = String.duplicate("long/", 45) <> "file.ex"

    spawn =
      call(
        "spawn",
        %{"name" => "docs", "paths" => ["doc\ns", path], "task" => "Edit"},
        "team_write"
      )

    assert [{:tool_heading, _, :write, _, "spawn · docs · Edit"}] = ToolText.call(spawn)
    assert [{:tool_heading, _, :approval, _, _} | approval] = ToolText.approval(spawn)
    assert {:tool_detail, "c", :ordinary, path} in approval
    assert {:tool_detail, "c", :ordinary, "doc\\ns"} in approval

    digest = String.duplicate("a", 64)
    digests = [%{"name" => "docs", "digest" => digest}]
    integrate = call("integrate", %{"digests" => digests}, "team_write")
    assert [{:tool_heading, _, :write, _, "integrate · docs"}] = ToolText.call(integrate)

    assert {:tool_detail, "c", :ordinary, "docs · " <> digest} in ToolText.approval(integrate)

    mixed = put_in(integrate.arguments["paths"], ["unrelated"])
    assert {:tool_detail, "c", :ordinary, "docs · " <> digest} in ToolText.approval(mixed)
    refute {:tool_detail, "c", :ordinary, "unrelated"} in ToolText.approval(mixed)

    assert [{:tool_heading, _, :approval, _, _} | _] = ToolText.approval(call("wait"))

    assert [{:tool_heading, _, :approval, _, _} | _] =
             ToolText.approval(call("unknown", %{"digests" => "old format"}, "team_write"))
  end
end
