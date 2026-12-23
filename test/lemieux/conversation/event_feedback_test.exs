defmodule Lemieux.Conversation.EventFeedbackTest do
  use ExUnit.Case, async: true
  alias Lemieux.Conversation

  test "a budget stop returns control with spend, estimate and cap kept distinct" do
    {busy, [{:prompt, _}]} = Conversation.input(Conversation.new(), "check it")
    assert busy.busy?
    event = {:finished, {:budget, %{spent: 2, estimate: nil, cap: 3}}}
    {idle, effects} = Conversation.event(busy, event)
    refute idle.busy?
    assert :ready in effects

    assert {:say, "stopped before the next request: $2 spent + unknown estimated, cap $3"} in effects
  end

  test "failed user commands only offer another prompt when idle" do
    idle = Conversation.new()

    for {event, message} <- [
          {:clear_result, "could not clear"},
          {:compaction_result, "could not summarise"},
          {:undo_result, "could not undo"},
          {:rewind_result, "could not undo"},
          {:mcp_prompts_result, "could not list MCP prompts"}
        ] do
      assert {^idle, [{:say, text}, :ready]} =
               Conversation.event(idle, {event, {:error, "failed"}})

      assert text == message <> ": failed"
      busy = %{idle | busy?: true}
      assert {^busy, [{:say, ^text}]} = Conversation.event(busy, {event, {:error, "failed"}})
    end

    assert {^idle, [{:say, "could not record opportunities: failed"}, :ready]} =
             Conversation.event(idle, {:opportunities_result, {:error, "failed"}})
  end

  test "background feedback cannot finish a turn or silently grant priority" do
    busy = %{Conversation.new() | busy?: true, priority: "priority"}

    for event <- [{:feedback_anchors, []}, {:reflection_result, :ok}, {:route_observation, %{}}] do
      assert {^busy, []} = Conversation.event(busy, event)
    end

    for {event, reason} <- [
          {{:retry_result, {:error, :busy}}, "still running"},
          {{:retry_result, {:error, "offline"}}, "could not retry: offline"},
          {{:compaction_failed, "offline"}, "could not summarise the conversation: offline"}
        ] do
      assert {^busy, [{:say, text}]} = Conversation.event(busy, event)
      assert text =~ reason
    end

    assert {%{busy?: true, priority: nil}, [{:say, text}]} =
             Conversation.event(busy, {:priority_changed, "priority", nil})

    assert text =~ "using the connection default"
    assert {%{priority: nil}, []} = Conversation.event(busy, {:priority_changed, "standard", nil})
  end

  test "an unavailable remote tool names its server, and an empty catalogue is explicit" do
    state = Conversation.new()
    status = %{name: "read", source: {:mcp, "repo"}, enabled?: false}

    assert {^state, [{:say, "read · MCP repo · disabled"}]} =
             Conversation.event(state, {:tools_status, [status]})

    assert {^state, [{:say, "no tools are currently available"}]} =
             Conversation.event(state, {:tools_status, []})
  end
end
