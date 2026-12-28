Code.require_file("../../examples/agents/review-chat/host.exs", __DIR__)

defmodule Lemieux.ReviewChatExampleTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  alias Lemieux.Agent.Channel
  alias Lemieux.CLI
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store
  alias ReviewChat.Inbox
  alias ReviewChat.Outbox
  alias ReviewChat.Slack

  @dir Path.expand("../../examples/agents/review-chat", __DIR__)
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    [first, second] = File.read!(Path.join(@dir, "events.json")) |> JSON.decode!()
    # Stand in for the application's authenticated deliveries and current membership.
    records = %{job1: first, job2: second}

    state = %{
      fetch: &Map.fetch(records, &1),
      bot: "BOT",
      room: "C1",
      actor: &Map.fetch(%{"U1" => "maya", "U2" => "ben"}, &1)
    }

    store = Store.JSONL.new(Path.join(dir, "sessions"))

    opts = [
      supervisor: __MODULE__,
      store: store,
      scope: "ops",
      installation: "T1",
      agent: "reviewer",
      cwd: dir,
      adapter: {Slack, state}
    ]

    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    %{opts: opts, store: store, first: first, second: second, state: state}
  end

  defp bind(opts, script, name \\ "review-chat") do
    provider = Scripted.new(script)
    {:ok, binding} = ReviewChat.bind(name, Keyword.put(opts, :provider, provider))
    {binding, provider}
  end

  test "a Phoenix worker can answer a second participant after a full runtime restart", ctx do
    {binding, provider} =
      bind(ctx.opts, [
        Scripted.tool_call("lookup", "read_build", %{}),
        Scripted.thinking("private reasoning", "Build 42 failed.")
      ])

    assert {:ok, report} =
             with_io(fn ->
               CLI.run(["explain", "--config", "none", "--agent", @dir],
                 channel_bindings: [binding]
               )
             end)

    assert JSON.decode!(report)["channels"]["review-chat"]["bound"]
    assert {:ok, reply} = Channel.handle(binding, ctx.first, :job1)
    assert [_, last] = Scripted.requests(provider)
    tool_result = Enum.find(last.entries, &(&1.type == :tool_result))
    assert tool_result.payload["output"] =~ "inventory_test.exs"
    assert reply.text == "Build 42 failed."
    assert :ok = stop_supervised(Lemieux.Supervisor)
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    {next, provider} = bind(ctx.opts, [Scripted.complete("inventory_test.exs")])
    assert {:ok, ^reply} = Channel.handle(next, ctx.first, :job1)
    assert {:ok, follow_up} = Channel.handle(next, ctx.second, :job2)
    assert follow_up.session_id == reply.session_id
    assert [request] = Scripted.requests(provider)
    assert Enum.count(request.entries, &(&1.type == :user)) == 2
    body = Slack.body(follow_up)
    assert body["text"] == "inventory_test.exs"
    assert body["channel"] == "C1"
    assert body["thread_ts"] == ctx.first["event"]["ts"]
    refute JSON.encode!(body) =~ "private reasoning"
    refute JSON.encode!(body) =~ "Expected zero"
    assert {:ok, [_]} = Store.list_sessions(ctx.store)
  end

  test "only a matching authenticated delivery can reach the configured room", ctx do
    {binding, provider} = bind(ctx.opts, [])
    assert :ignore = Channel.handle(binding, put_in(ctx.first, ["event", "bot_id"], "B"), :job1)
    assert :ignore = Channel.handle(binding, put_in(ctx.first, ["event", "user"], "BOT"), :job1)

    assert :ignore =
             Channel.handle(
               binding,
               put_in(ctx.first, ["event", "subtype"], "message_changed"),
               :job1
             )

    assert :ignore = Channel.handle(binding, ctx.second, :job2)
    assert {:error, :unauthorized} = Channel.handle(binding, ctx.first, :job2)
    changed = put_in(ctx.first, ["event", "text"], "changed")
    assert {:error, :unauthorized} = Channel.handle(binding, changed, :job1)
    {other, _} = bind(Keyword.put(ctx.opts, :installation, "T2"), [])
    assert {:error, :unauthorized} = Channel.handle(other, ctx.first, :job1)
    assert Scripted.requests(provider) == []
  end

  test "a separate application inbox cannot join Slack history", ctx do
    {slack, _} = bind(ctx.opts, [Scripted.complete("in Slack")])
    assert {:ok, first} = Channel.handle(slack, ctx.first, :job1)
    task = %{id: "Ev1", thread: "task-1", text: "what failed?"}

    authorize = fn
      :input, %{message: %{id: "Ev1"}}, :logged_in -> {:ok, "maya"}
      _, _, _ -> {:error, :unauthorized}
    end

    {inbox, provider} =
      bind(
        Keyword.put(ctx.opts, :adapter, {Inbox, authorize}),
        [Scripted.complete("in inbox")],
        "inbox"
      )

    assert {:ok, second} = Channel.handle(inbox, task, :logged_in)
    refute second.session_id == first.session_id
    assert [request] = Scripted.requests(provider)
    assert Enum.count(request.entries, &(&1.type == :user)) == 1
    assert {:error, :unauthorized} = Channel.handle(inbox, task, :expired)
  end

  test "delivery is independent of model work and ambiguous publication needs reconciliation",
       ctx do
    {binding, provider} = bind(ctx.opts, [Scripted.complete("hello <!channel> & <@U3>")])
    assert {:ok, reply} = Channel.handle(binding, ctx.first, :job1)
    body = Slack.body(reply)
    assert body["text"] == "hello &lt;!channel&gt; &amp; &lt;@U3&gt;"
    assert %{"mrkdwn" => false, "unfurl_links" => false} = body
    dir = Path.join(ctx.tmp_dir, "outbox")

    assert {:error, :uncertain} =
             Outbox.deliver(dir, reply, fn "T1", ^body -> {:error, :timeout} end)

    never = fn _, _ -> flunk("ambiguous or acknowledged post repeated") end
    assert {:error, :uncertain} = Outbox.deliver(dir, reply, never)
    assert :ok = Outbox.reconcile(dir, reply, :absent)
    assert {:ok, "slack-ts"} = Outbox.deliver(dir, reply, fn "T1", ^body -> {:ok, "slack-ts"} end)
    assert {:error, :check_receipt} = Outbox.reconcile(dir, reply, :absent)
    assert {:ok, "slack-ts"} = Outbox.deliver(dir, reply, never)
    assert length(Scripted.requests(provider)) == 1
  end
end
