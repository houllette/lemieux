defmodule Lemieux.Agent.ChannelTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Channel
  alias Lemieux.Agent.Definition
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir
  @dir Path.expand("../../../examples/agents/review-chat", __DIR__)
  @event %{id: "1", conversation: ["room", "thread"], trigger: "mention", text: "status?"}
  @reply %{@event | trigger: "thread_reply", id: "2", text: "why?"}

  defmodule Adapter do
    @behaviour Channel.Adapter
    def name, do: "slack"
    def decode(_state, :ignore), do: :ignore
    def decode(_state, event), do: {:ok, event}

    def authorize(%{token: token}, :input, %{message: _}, {token, actor}), do: {:ok, actor}

    def authorize(%{token: token}, :approval, %{decision: :allow_once}, {token, "admin"}),
      do: {:ok, "admin"}

    def authorize(_, _, _, _), do: {:error, :unauthorized}
  end

  defmodule Build do
    @behaviour Lemieux.Tool
    def name, do: "read_build"
    def description, do: "Read the latest build."
    def schema, do: %{"type" => "object", "properties" => %{}}
    def run(_, _), do: {:ok, "private build output"}
  end

  setup %{tmp_dir: dir} do
    runtime = :"channel_#{System.unique_integer([:positive])}"
    start_supervised!(Supervisor.child_spec({Lemieux.Supervisor, name: runtime}, id: runtime))
    store = JSONL.new(dir)
    token = make_ref()
    {:ok, agent} = Definition.load(@dir, tool_registry: [Build])

    opts = [
      scope: "acme",
      agent: "reviewer",
      installation: "T1",
      adapter: {Adapter, %{token: token}},
      supervisor: runtime,
      store: store,
      tool_registry: [Build],
      allow_tools: ["read_build"],
      cwd: dir
    ]

    %{
      agent: agent,
      opts: opts,
      store: store,
      runtime: runtime,
      maya: {token, "maya"},
      ben: {token, "ben"},
      admin: {token, "admin"}
    }
  end

  defp bind(ctx, script, overrides \\ []) do
    opts = Keyword.merge(ctx.opts, overrides)
    provider = Scripted.new(script)

    assert {:ok, binding} =
             Channel.bind(ctx.agent, "review-chat", Keyword.put(opts, :provider, provider))

    {binding, provider}
  end

  test "binding checks adapter, declaration and grants, and inspection hides runtime options",
       ctx do
    opts = Keyword.put(ctx.opts, :provider, Scripted.new([]))
    assert {:error, :unknown_channel} = Channel.bind(ctx.agent, "missing", opts)
    assert {:error, :adapter_mismatch} = Channel.bind(ctx.agent, "inbox", opts)

    assert {:error, {:tools_not_allowed, ["read_build"]}} =
             Channel.bind(ctx.agent, "review-chat", Keyword.delete(opts, :allow_tools))

    assert {:error, _} =
             Channel.bind(ctx.agent, "review-chat", Keyword.delete(opts, :tool_registry))

    assert {:ok, binding} = Channel.bind(ctx.agent, "review-chat", opts)
    assert {:ok, report} = Definition.describe(@dir, [binding])
    assert report["channels"]["review-chat"]["bound"]
    refute report["channels"]["inbox"]["bound"]
    assert report["tools"] == [%{"name" => "read_build", "status" => "bound"}]
    refute inspect(binding) =~ "token"
    refute JSON.encode!(report) =~ "acme"
  end

  test "only authorized starters create sessions and each address component isolates history",
       ctx do
    {binding, provider} = bind(ctx, [Scripted.complete("OK")])
    assert :ignore = Channel.handle(binding, :ignore, nil)
    assert :ignore = Channel.handle(binding, @reply, ctx.maya)
    assert {:error, :unauthorized} = Channel.handle(binding, @event, nil)

    assert {:error, :invalid_message} =
             Channel.handle(binding, %{@event | conversation: []}, ctx.maya)

    assert {:ok, []} = Store.list_sessions(ctx.store)
    assert Scripted.requests(provider) == []
    assert {:ok, reply} = Channel.handle(binding, @event, ctx.maya)

    for opts <- [[scope: "other"], [agent: "other"], [installation: "T2"]] do
      {other, _} = bind(ctx, [], opts)
      assert :ignore = Channel.handle(other, @reply, ctx.ben)
    end

    assert :ignore =
             Channel.handle(binding, %{@reply | conversation: ["other", "thread"]}, ctx.ben)

    assert reply.address.conversation == @event.conversation
    assert reply.address.name == "review-chat"
  end

  test "retries return the original committed reply after a later turn with fresh authority",
       ctx do
    owner = self()

    hook = fn _, context ->
      send(owner, {:input, context.current_input})
      :allow
    end

    {binding, provider} =
      bind(ctx, [Scripted.complete("red"), Scripted.complete("test failure")],
        hooks: [user_prompt: hook]
      )

    assert {:ok, first} = Channel.handle(binding, @event, ctx.maya)
    assert_receive {:input, %{actor: "maya", attested?: true, channel: "review-chat"}}
    assert {:ok, second} = Channel.handle(binding, @reply, ctx.ben)
    assert_receive {:input, %{actor: "ben", attested?: true}}
    assert first.session_id == second.session_id
    assert first.id != second.id
    assert first.text == "red"
    assert second.text == "test failure"
    assert {:ok, ^first} = Channel.handle(binding, @event, ctx.maya)
    assert {:error, :unauthorized} = Channel.handle(binding, @event, :expired)
    assert {:error, :event_conflict} = Channel.handle(binding, @event, ctx.ben)

    assert {:error, :event_conflict} =
             Channel.handle(binding, %{@event | text: "changed"}, ctx.maya)

    assert [_, last] = Scripted.requests(provider)

    # Authentication permits a reply. The external channel text has no
    # authored spans approved for durable capture.
    refute Enum.any?(last.entries, &(&1.type == :user and Index.eligible?(&1)))

    assert Enum.filter(last.entries, &(&1.type == :user)) |> Enum.map(& &1.payload["text"]) ==
             ["status?", "why?"]

    assert Lemieux.sessions(ctx.runtime) == []
  end

  test "redaction leaves references literal and retries compare the submitted event", ctx do
    File.write!(Path.join(ctx.tmp_dir, "notes.md"), "local fixture")
    redact = fn _, _ -> {:rewrite, "Review @notes.md"} end
    {binding, provider} = bind(ctx, [Scripted.complete("done")], hooks: [user_prompt: redact])

    assert {:ok, reply} = Channel.handle(binding, @event, ctx.maya)
    assert {:ok, ^reply} = Channel.handle(binding, @event, ctx.maya)

    assert {:error, :event_conflict} =
             Channel.handle(binding, %{@event | text: "different input"}, ctx.maya)

    assert [request] = Scripted.requests(provider)

    assert Enum.find(request.entries, &(&1.type == :user)).payload == %{
             "text" => "Review @notes.md"
           }
  end

  test "active approvals bypass queued messages and bind to one challenge", ctx do
    owner = self()

    {binding, provider} =
      bind(
        ctx,
        [
          Scripted.tool_call("b", "read_build", %{}),
          Scripted.complete("done"),
          Scripted.complete("follow-up")
        ],
        hooks: [before_tool_call: fn _, _ -> :pending end],
        on_approval: fn request, tool -> send(owner, {:approval, request, tool}) end
      )

    task = Task.async(fn -> Channel.handle(binding, @event, ctx.maya) end)
    assert_receive {:approval, request, %{name: "read_build"}}
    next = Task.async(fn -> Channel.handle(binding, @reply, ctx.ben) end)

    assert {:error, :unattested} =
             Channel.resolve(binding, @event.conversation, request, :allow_once, ctx.ben)

    assert {:error, :wrong_conversation} =
             Channel.resolve(binding, ["wrong"], request, :allow_once, ctx.admin)

    assert {:error, :stale_approval} =
             Channel.resolve(
               binding,
               @event.conversation,
               %{request | nonce: "old"},
               :allow_once,
               ctx.admin
             )

    assert :ok = Channel.resolve(binding, @event.conversation, request, :allow_once, ctx.admin)
    assert {:ok, %{text: "done"}} = Task.await(task)
    assert {:ok, %{text: "follow-up"}} = Task.await(next)

    assert {:error, :stale_approval} =
             Channel.resolve(binding, @event.conversation, request, :allow_once, ctx.admin)

    assert [_, response, _] = Scripted.requests(provider)

    assert Enum.any?(
             response.entries,
             &(&1.type == :tool_result and &1.payload["output"] == "private build output")
           )
  end

  test "the same definition supports one-shot JSON and ordinary conversation text", ctx do
    dir = Path.join(ctx.tmp_dir, "dual")
    File.cp_r!(@dir, dir)
    File.write!(Path.join(dir, "result.schema.json"), ~s({"type":"object","properties":{}}))
    {:ok, agent} = Definition.load(dir, tool_registry: [Build])
    opts = Keyword.take(ctx.opts, [:supervisor, :store, :tool_registry, :cwd])
    provider = Scripted.new([Scripted.complete("{}")])

    assert {:ok, %{structured_result: %{"status" => "validated"}}} =
             Definition.run(agent, "review", Keyword.put(opts, :provider, provider))

    {binding, chat_provider} = bind(%{ctx | agent: agent}, [Scripted.complete("ordinary text")])
    assert {:ok, %{text: "ordinary text"}} = Channel.handle(binding, @event, ctx.maya)
    assert [one_shot] = Scripted.requests(provider)
    assert [chat] = Scripted.requests(chat_provider)
    assert one_shot.system =~ "conforming to this schema"
    refute chat.system =~ "conforming to this schema"
  end

  test "concurrent duplicates reach the provider only once", ctx do
    {binding, provider} = bind(ctx, [Scripted.complete("once")])

    results =
      1..6
      |> Task.async_stream(fn _ -> Channel.handle(binding, @event, ctx.maya) end)
      |> Enum.to_list()

    assert [{:ok, {:ok, %{text: "once"}}}] = Enum.uniq(results)
    assert length(Scripted.requests(provider)) == 1
  end

  test "a missing final receipt leaves an uncertain outcome after restart", ctx do
    {binding, _} = bind(ctx, [Scripted.complete("committed")])
    assert {:ok, %{session_id: id}} = Channel.handle(binding, @event, ctx.maya)
    assert {:ok, entries} = Store.read(ctx.store, id)
    # Simulate losing the worker after the model answered, before the receipt.
    {history, [%{type: :extension_state}]} = Enum.split(entries, -1)
    restored = JSONL.new(Path.join(ctx.tmp_dir, "restored"))
    assert :ok = Store.append(restored, id, history)
    {restarted, provider} = bind(ctx, [], store: restored)
    assert {:error, :outcome_unknown} = Channel.handle(restarted, @event, ctx.maya)
    assert Scripted.requests(provider) == []
  end

  test "a profile revision cannot silently take over the old thread", ctx do
    {binding, _} = bind(ctx, [Scripted.complete("original")])
    assert {:ok, _} = Channel.handle(binding, @event, ctx.maya)
    changed = put_in(ctx.agent.profile["options"]["system"], "changed instructions")
    {revised, provider} = bind(changed, [])
    assert {:error, :binding_changed} = Channel.handle(revised, @reply, ctx.ben)
    assert Scripted.requests(provider) == []
  end

  test "a terminal failure has no deliverable text or automatic retry", ctx do
    {binding, provider} = bind(ctx, [Scripted.complete("partial", finish_reason: :length)])
    assert {:error, :incomplete_turn} = Channel.handle(binding, @event, ctx.maya)
    assert {:error, :incomplete_turn} = Channel.handle(binding, @event, ctx.maya)
    assert length(Scripted.requests(provider)) == 1
  end
end
