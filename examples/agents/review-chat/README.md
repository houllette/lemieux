# A build reviewer in Slack and an application inbox

Maya asks whether the build passed. The reviewer reads a local build record
and replies in the thread. Ben asks which check failed. The application can
restart between those messages. Ben gets the thread's history and his own
permissions.

The [profile](profile.json) requests one tool. The [channel declarations](channels.json)
describe when conversations start and continue. The [host](host.exs) supplies
the tool, a Slack adapter, a task inbox adapter and an example delivery
receipt. None of this starts an HTTP server or connects to Slack.

## Try the conversation offline

From the checkout root, inspect the unbound definition and run the example
tests. The tests use the [saved deliveries](events.json), a scripted provider
and a temporary transcript store.

```sh
mix lmx explain --config none --agent examples/agents/review-chat
mix test test/lemieux/review_chat_example_test.exs test/lemieux/agent/channel_test.exs
```

For an interactive run, start `iex -S mix`. Each run uses a fresh local
store. The two job references stand in for records authenticated by the app.

```elixir
alias Lemieux.Agent.{Channel, Definition}
alias Lemieux.Providers.Scripted
alias ReviewChat.Slack

dir = "examples/agents/review-chat"
Code.require_file(Path.join(dir, "host.exs"))
[first, second] = Path.join(dir, "events.json") |> File.read!() |> JSON.decode!()
jobs = %{job1: first, job2: second}
members = %{"U1" => "maya", "U2" => "ben"}
access = %{room: "C1", bot: "BOT", fetch: &Map.fetch(jobs, &1), actor: &Map.fetch(members, &1)}
{:ok, runtime} = Lemieux.Supervisor.start_link(name: ReviewDemo.Runtime)
store = Lemieux.Store.JSONL.new(Path.join("tmp/review-chat", Lemieux.ID.generate()))
provider = Scripted.new([
  Scripted.tool_call("build", "read_build", %{}),
  Scripted.complete("Build 42 failed."),
  Scripted.complete("The inventory check failed.")
])
{:ok, chat} = ReviewChat.bind("review-chat",
  scope: "operations", agent: "reviewer", installation: "T1",
  adapter: {Slack, access}, supervisor: ReviewDemo.Runtime, store: store, provider: provider)

{:ok, report} = Definition.describe(dir, [chat])
report["channels"]
{:ok, answer} = Channel.handle(chat, first, :job1)
{:ok, follow_up} = Channel.handle(chat, second, :job2)
true = answer.session_id == follow_up.session_id
{:ok, ^answer} = Channel.handle(chat, first, :job1)
Slack.body(follow_up)
Supervisor.stop(runtime)
```

The runtime can also be stopped after the first answer. Remount it under
the same name and supply the same store when rebuilding the binding. The
[example test](../../../test/lemieux/review_chat_example_test.exs) does this
and checks that the resumed model request contains exactly two user messages.

## Connect a Phoenix worker

1. Your endpoint authenticates the request, chooses the tenant and installed
   app, records the delivery and acknowledges it. Follow Slack's
   [request verification](https://docs.slack.dev/authentication/verifying-requests-from-slack/)
   and [Events API](https://docs.slack.dev/apis/events-api/) guidance. Use
   a job reference that clients cannot supply as proof.
2. The worker chooses a binding from the authenticated installation and room.
   Replace the two fixture lookups with reads of the recorded delivery and
   current room membership. Dispatch with `Channel.handle/3`. The adapter
   maps an [app mention](https://docs.slack.dev/reference/events/app_mention/)
   to the thread root and allows subsequent thread messages. It filters
   bot messages, edits and duplicate message notifications for mentions.
3. Apply the application's publication policy. Save the reply in an outbox
   keyed by `reply.id`. `Slack.body/1` prepares a
   [chat.postMessage](https://docs.slack.dev/reference/methods/chat.postMessage/)
   body for the original channel and root timestamp. Supply the installation's
   credentials in the host transport. Map a confirmed successful response
   to `{:ok, ts}`. A transport timeout leaves delivery uncertain.

`ReviewChat.Outbox.deliver(dir, reply, post)` demonstrates a local receipt.
The function takes an application-owned directory and a two-argument
transport receiving the installation ID and request body. It reserves the
reply before sending. After an interrupted send, stop the original worker,
check the remote thread, then call `Outbox.reconcile/3` with
`{:sent, ts}` or a confirmed `:absent`. A real application can keep the job,
reply, and delivery state together in its database. Recheck publication
permission before retries. A model answer can still contain private text.

## Use a task view and approval cards

Bind `"inbox"` with `adapter: {ReviewChat.Inbox, policy}`. The task view
passes `%{thread: task_id, id: message_id, text: text}` and a host proof.
The policy receives the operation, context and proof. Check membership in
that task and bind the proof to the message. A scheduled task can start a
new inbox message under its own identity. The application owns the clock.

To require human review, include the following options when binding.

```elixir
hooks: [before_tool_call: fn _call, _context -> :pending end],
on_approval: fn request, call -> MyApp.Cards.open(request, call) end
```

Keep the live challenge in the application and render a safe preview. After
the person authenticates and chooses a decision, resolve it in a separate
worker with `Channel.resolve(inbox, [task_id], request, :allow_once, proof)`.
Verify the actor, address, request ID, scope and decision using the policy's
`:approval` branch. For Slack, supply the same check through the adapter's
`:approve` callback. The example defaults to refusing Slack approval.
Ordinary messages queue behind a pending call. They cannot approve it.
Restarting the runtime invalidates the live request.

See [Agent channels](../../../docs/embedding.md#agent-channels) for the
single-runtime ownership rule, session budgets and interrupted turns.
