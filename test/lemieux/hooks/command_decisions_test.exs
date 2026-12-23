defmodule Lemieux.Hooks.CommandDecisionsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  alias Lemieux.Hooks
  alias Lemieux.Hooks.Command
  alias LemieuxTest.Shell

  @moduletag :tmp_dir
  @call %{id: "c1", name: "read", arguments: %{"path" => "example"}}

  setup %{tmp_dir: dir} do
    %{context: %{cwd: dir, session_id: "s1", environment: Lemieux.Environment.local()}}
  end

  test "the stop matcher and the hook's decision both have to block completion", %{context: ctx} do
    command = %Command{
      command: ~s|cat > input.json; echo '{"decision":"block","reason":"verify"}'|,
      matcher: "^stop$"
    }

    assert :allow = Hooks.stop([stop: command], :cancelled, ctx)
    refute File.exists?(Path.join(ctx.cwd, "input.json"))

    assert {:deny, "verify"} =
             Hooks.stop([stop: command], :stop, Map.put(ctx, :stop_hook_active, true))

    assert %{
             "hook_event_name" => "agentStop",
             "stop_reason" => "stop",
             "stop_hook_active" => true
           } =
             ctx.cwd |> Path.join("input.json") |> File.read!() |> JSON.decode!()

    assert :allow = Hooks.stop([stop: reply(%{continue: false})], :stop, ctx)

    assert {:deny, "missing checks"} =
             Hooks.stop(
               [
                 stop:
                   reply(%{
                     permissionDecision: "deny",
                     permissionDecisionReason: "missing checks"
                   })
               ],
               :stop,
               ctx
             )

    assert {:deny, "blocked"} = Hooks.stop([stop: block()], :stop, ctx)
  end

  test "observers receive the correct event, match the end reason and cannot reverse an action",
       %{context: ctx} do
    path = Path.join(ctx.cwd, "observed")
    observer = %Command{command: "cat > " <> Shell.quoted(path)}
    assert :ok = Hooks.error([error: observer], {:transport, :closed}, ctx)

    assert %{"hook_event_name" => "errorOccurred", "error" => "{:transport, :closed}"} =
             read(path)

    ending = %{observer | matcher: "^normal$"}
    assert :ok = Hooks.session_end([session_end: ending], "different", ctx)
    assert read(path)["hook_event_name"] == "errorOccurred"
    assert :ok = Hooks.session_end([session_end: ending], "normal", ctx)
    assert %{"hook_event_name" => "sessionEnd", "reason" => "normal"} = read(path)

    log =
      capture_log(fn ->
        assert :ok = Hooks.attention([attention: block()], %{state: :working}, ctx)
      end)

    assert log =~ "already happened: blocked"
  end

  test "an attention observer receives the notification appropriate to its dialect", %{
    context: ctx
  } do
    File.mkdir!(Path.join(ctx.cwd, "hooks"))
    observer = %Command{command: "cat > event", cwd: "hooks"}
    path = Path.join([ctx.cwd, "hooks", "event"])

    assert :ok =
             Hooks.attention(
               [attention: observer],
               %{state: :waiting, kind: :question, count: 2},
               ctx
             )

    assert %{"hook_event_name" => "attention", "state" => "waiting", "count" => 2} = read(path)
    refute Map.has_key?(read(path), "message")

    for {attention, phrase} <- [
          {%{state: :waiting, kind: :question}, "your answer"},
          {%{state: :waiting, kind: :approval}, "permission"},
          {%{state: :working}, "working again"}
        ] do
      assert :ok = Hooks.attention([attention: %{observer | dialect: :claude}], attention, ctx)
      assert read(path)["message"] =~ phrase
    end
  end

  test "denials take precedence over prompt replacement and simultaneous permission grants", %{
    context: ctx
  } do
    allow = reply(%{decision: "allow"})
    rewrite = reply(%{updated_prompt: "replacement"})

    deny =
      reply(%{decision: "block", permissionDecision: "allow", updated_prompt: "must not run"})

    assert {:ok, "replacement"} =
             Hooks.user_prompt([user_prompt: rewrite, user_prompt: allow], "hello", ctx)

    assert {:deny, "hook denied the action"} =
             Hooks.user_prompt([user_prompt: deny], "hello", ctx)

    inspect_approval = fn _call, context ->
      assert context.approved_by == "hook " <> String.slice(allow.command, 0, 60)
      :allow
    end

    assert {:ok, %{"path" => "example"}, []} =
             Hooks.authorize_tool_call(
               [before_tool_call: allow, before_tool_call: inspect_approval],
               @call,
               ctx
             )

    assert {:deny, "blocked"} = Hooks.user_prompt([user_prompt: block()], "hello", ctx)

    assert {:deny, "hook denied the action"} =
             Hooks.before_tool_call([before_tool_call: deny], @call, ctx)

    assert {:deny, "42"} =
             Hooks.before_tool_call(
               [before_tool_call: reply(%{decision: "deny", reason: 42})],
               @call,
               ctx
             )

    assert {:deny, "a hook stopped the agent"} =
             Hooks.user_prompt(
               [user_prompt: reply(%{continue: false, stopReason: ""})],
               "hello",
               ctx
             )
  end

  test "invalid command output is visible without inventing a decision or post-tool feedback", %{
    context: ctx
  } do
    bad = %Command{name: "malformed", command: "echo '[]'"}

    log =
      capture_log(fn ->
        assert :allow = Hooks.stop([stop: bad], :stop, ctx)

        assert {:ok, %{"path" => "example"}, []} =
                 Hooks.authorize_tool_call([before_tool_call: bad], @call, ctx)

        assert [] ==
                 Hooks.after_tool_call_feedback([after_tool_call: bad], @call, {:ok, "done"}, ctx)

        assert :ok = Hooks.error([error: bad], :closed, ctx)

        assert :ok =
                 Hooks.session_end([session_end: reply(%{systemMessage: "done"})], :normal, ctx)
      end)

    assert length(Regex.scan(~r/returned JSON that was not an object/, log)) == 4
    assert log =~ "says: done"
  end

  defp read(path), do: path |> File.read!() |> JSON.decode!()
  defp reply(map), do: %Command{command: "printf %s " <> Shell.quoted(JSON.encode!(map))}
  defp block, do: %Command{command: ~s|echo '{"reason":"blocked"}'; exit 2|}
end
