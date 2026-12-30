defmodule Lemieux.Conversation.Command.TeamTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.Conversation
  alias Lemieux.Conversation.Command.Team, as: Command
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  test "inspection remains available mid-turn and completions cannot change a team" do
    busy = %{Conversation.new(commands: [Command]) | busy?: true}
    assert {^busy, [{:team, :status, nil}]} = Conversation.input(busy, "/team")

    assert {^busy, [{:team, :message, {"qa", "run  checks\nthen report"}}]} =
             Conversation.input(busy, "/team message qa run  checks\nthen report")

    assert Command.completions("", busy) == ~w(members tasks board)
    assert Command.completions("m", busy) == ["members"]
    assert Command.completions("s", busy) == []
    assert Conversation.help(busy, nil) =~ "/team"
    assert Conversation.command_action?(busy, {:team, :pause, nil})

    for invalid <- ["message qa", "board after -1", "board after x", "board @", "stop all"] do
      assert {^busy, [{:say, hint}]} = Conversation.input(busy, "/team " <> invalid)
      assert hint =~ "/team message NAME TEXT"
    end
  end

  test "board filters and cursors are explicit and the first page can start at zero" do
    for {input, opts} <- [
          {"board", %{}},
          {"board @qa", %{"member" => "qa"}},
          {"board api", %{"topic" => "api"}},
          {"board #api after 2", %{"topic" => "api", "after" => 2}},
          {"board @qa after 0", %{"member" => "qa", "after" => 0}},
          {"board after 5", %{"after" => 5}}
        ] do
      assert [{:team, :board, ^opts}] = Command.parse(input, nil)
    end
  end

  test "a reply from before a session switch cannot print the prior team's messages" do
    assert run(nil, "") =~ "No session"
    assert Dispatch.answer("draft", host(self()), {:team_result, {nil, "prior"}}) == "draft"
  end

  test "a person inspects, holds new work, directs the team and stops without invoking the lead",
       ctx do
    {parent, lead} = SessionFixtures.start_session(ctx, [], cwd: ctx.tmp_dir)
    assert run(parent, "") =~ "No team"
    provider = Scripted.new([Scripted.complete("traces ok"), Scripted.complete("checked")])
    args = %{"action" => "spawn", "name" => "qa", "task" => "Review traces"}

    assert {:ok, %{"session_id" => id}} =
             Team.command(parent, args, providers: %{"researcher" => provider})

    assert {:ok, _} = Team.command(parent, %{"action" => "wait", "until" => "idle"})
    assert run(parent, "") =~ "qa · idle"
    assert run(parent, "members") =~ id
    assert run(parent, "tasks") =~ "Review traces"
    assert run(parent, "pause") =~ "Running turns can finish"
    assert run(parent, "") =~ "paused"
    assert run(parent, "resume") =~ "resumed"
    assert run(parent, "swarm") =~ "swarm"
    assert run(parent, "orchestrate") =~ "orchestrated"
    assert run(parent, "message missing test") =~ "member not found"
    assert run(parent, "message qa " <> String.duplicate("a", 4100)) =~ "4096"
    assert run(parent, "message qa check the timings") =~ "Message sent to qa."
    assert run(parent, "board @qa after 0") =~ "check the timings"
    refute run(parent, "board unrelated") =~ "check the timings"
    assert {:ok, _} = Team.command(parent, %{"action" => "wait", "until" => "idle"})
    assert run(parent, "board @qa") =~ "checked"
    assert length(Scripted.requests(provider)) == 2
    assert run(parent, "stop") =~ "stopped"
    assert run(parent, "") =~ "stopped"
    assert run(parent, "resume") =~ "No live team"
    assert Scripted.requests(lead) == []
  end

  defp host(session) do
    Dispatch.new(
      session: session,
      commands: [Command],
      say: fn _, text -> text end,
      write: fn acc, _ -> acc end,
      react: fn acc, _ -> acc end,
      fold: fn acc, _ -> acc end,
      run: fn _, work -> work.() end
    )
  end

  defp run(session, input) do
    [action] = Command.parse(input, nil)
    host = host(session)

    case Dispatch.perform(nil, host, action) do
      {:team_result, {^session, _}} = reply -> Dispatch.answer(nil, host, reply)
      message -> message
    end
  end
end
