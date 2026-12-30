defmodule Lemieux.CLI.TeamViewTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.Tasks.TeamView

  @member %{
    "name" => "qa",
    "session_id" => "sid",
    "status" => "idle",
    "profile" => "researcher",
    "model" => "peer:test",
    "reasoning_effort" => "high",
    "task" => "Review\nchanges",
    "paths" => ["lib/work.ex"],
    "usage" => %{"requests" => 2, "input_tokens" => 45, "output_tokens" => 10, "cost_usd" => 0.1}
  }
  @team %{
    "id" => "team-123",
    "mode" => "orchestrated",
    "status" => "paused",
    "members" => [@member],
    "tasks" => [
      %{"id" => "t1", "status" => "reported", "owner" => "qa", "task" => "Review"},
      %{"id" => "t2", "status" => "pending", "task" => "Test", "dependencies" => ["t1"]}
    ],
    "messages" => [
      %{"seq" => 7, "from" => "qa", "topic" => "checks", "text" => "ready", "kind" => "review"},
      %{"seq" => 9, "from" => "lead", "to" => "qa", "text" => "go\n\e[1m10 fake"},
      %{"seq" => 10, "from" => "lead", "topic" => "team", "text" => "all"}
    ]
  }

  test "the overview stays compact and details disclose scope, routing, usage and dependencies" do
    overview = TeamView.format(@team, :status, nil)
    assert overview =~ "orchestrated · paused"
    assert overview =~ "qa · idle"
    assert overview =~ "Review changes"
    assert overview =~ "2 tasks"
    assert overview =~ "Member usage · 2 requests · 45 in · 10 out · $0.1"
    assert overview =~ "/team resume"
    refute overview =~ "sid"
    refute overview =~ "fake"

    details = TeamView.format(@team, :members, nil)
    assert details =~ "researcher · peer:test · high"
    assert details =~ "sid"
    assert details =~ "lib/work.ex"
    assert details =~ "2 requests · 45 in · 10 out · $0.1"
    assert TeamView.statistics(%{"usage" => %{"requests" => 1}}) == "1 request"
    refute TeamView.instructions(%{}) =~ "Owned paths"

    tasks = TeamView.format(@team, :tasks, nil)
    assert tasks =~ "t1 · reported · qa · Review"
    assert tasks =~ "t2 · pending · unassigned · Test"
    assert tasks =~ "depends on t1"

    history = TeamView.format(%{@team | "status" => "interrupted"}, :status, nil)
    assert history =~ "/team board"
    refute history =~ "/team resume"
    refute history =~ "/team message"
  end

  test "an estimated price and unreported tokens are distinct from measured usage" do
    usage = %{
      "input_tokens" => 0,
      "output_tokens" => 4,
      "usage_reported" => %{"input" => false},
      "cost_basis" => "api_equivalent",
      "cost_usd" => 0.4
    }

    metrics = TeamView.statistics(%{"usage" => usage})
    assert metrics =~ "tokens unavailable"
    refute metrics =~ "0 in"
    assert metrics =~ "~$0.4"

    partial = %{@member | "usage" => %{"requests" => 1}}
    team = %{@team | "members" => [partial, @member]}
    summary = TeamView.format(team, :status, nil)
    assert summary =~ "3 requests · tokens unavailable"
    refute summary =~ "45 in"
  end

  test "board pages retain their filter and cursor and never forge rows" do
    board = TeamView.format(@team, :board, nil)
    assert board =~ "7 · qa → #checks · review · ready"
    assert board =~ "9 · lead → qa · go\\n\\e[1m10 fake"
    assert board =~ "10 · lead → #team · all"
    refute board =~ "\e"

    assert board =~ "/team board after 0"
    qa = TeamView.format(@team, :board, %{"member" => "qa", "after" => 1})
    assert qa =~ "/team board @qa after 10"
    assert TeamView.format(@team, :board, %{"topic" => "checks"}) =~ "/team board checks after 0"
  end

  test "an empty team explains what fits in each view" do
    team = %{@team | "members" => [], "tasks" => [], "messages" => [], "status" => "running"}
    assert TeamView.format(team, :status, nil) =~ "No members"
    assert TeamView.format(team, :tasks, nil) =~ "No tasks"
    assert TeamView.format(team, :board, nil) =~ "No matching messages"
  end

  test "the operator can distinguish preserved patches and interrupted transactions", _ctx do
    member =
      Map.merge(@member, %{
        "cleanup" => "inspection_required",
        "preserved_digest" => "5d2c",
        "recovery_id" => "transaction-abcdef"
      })

    team = %{@team | "status" => "stopped", "members" => [member]}
    assert TeamView.format(team, :status, nil) =~ "inspection required"
    details = TeamView.format(team, :members, nil)
    assert details =~ "Team · team-123"
    assert details =~ "Preserved patch · 5d2c"
    assert details =~ "transaction-abcdef"
    assert details =~ "inspection required"
    refute TeamView.instructions(@member) =~ "inspection"
  end
end
