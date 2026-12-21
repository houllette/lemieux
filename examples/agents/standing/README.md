# Wake a named build reviewer

A team wants the same build policy in a new conversation tomorrow. The
[host](host.exs) uses the [review chat](../review-chat/README.md) event
adapter and outbox. Each new job starts a fresh one-shot definition.
It carries only the current decisions the event requires.

From the repository root, run the offline example and inspect its definition.

```sh
mix test test/lemieux/standing_example_test.exs --trace
mix lmx explain --config none --agent examples/agents/standing
```

The [executable fixture](../../../test/lemieux/standing_example_test.exs)
uses two verified actors, two workspaces and two named instances of the same
tool-free profile. The provider chooses a target from the evidence it actually
receives. No credentials, Slack traffic or hosted inference are involved.
The definition permits one request and 256 output tokens. The host caps the
turn at ten seconds. The script costs zero dollars. A host moving to a priced
provider must configure a dollar ceiling and supply pricing.

## Identity and decisions

The scheduler selects the installation, room, workspace and agent from its
own registry. Pass only an inbox reference to `Standing.wake(host, job)`.
The application must authenticate and persist each immutable event before
enqueueing it. The adapter rereads that event and resolves its current actor.
The host's `allow` callback must approve that actor, agent, workspace, event
type and disclosure of the associated inputs to this destination. In a
real installation bind this callback to current room membership and policy.
A scheduled producer can enqueue a registered event under a service identity
with its own authority and a stable ID for that schedule window.

| Trigger | Required decisions | Sharing |
| --- | --- | --- |
| Mention | `build.check`, `build.target`, `report.style` | Agent within this workspace and actor, project within the installation, and actor across explicitly approved workspaces and agents |
| Thread reply | `build.target` | Project only |
| Other | None | Ignored or rejected before dispatch |

Only the operator writes these decisions. After recording the operator's
instruction in the application, retain its original entry for redelivery.

```elixir
{:ok, grant} = Standing.grant(host, "maya", :project)
entry = Lemieux.Entry.new(:user, %{"text" => "staging"}, meta: %{"origin" => "operator"})
{:ok, row} = Lemieux.Memory.record(grant, {"operator", entry}, %{
  key: "build.target", excerpt: "staging"
})
```

Wake policies use read-only grants. They recheck all inputs and authority
during preparation and again before handing off the result. Each scope has
its own required request receipt. The incoming text stays literal and cannot
become an operator decision. A correction, withdrawal or expiry blocks stale
delivery. To forget, call `Lemieux.Memory.forget(grant, "build.target",
row["entry_id"])`. To stop, disable the route, deny further access and cancel
active workers. Caller loss terminates the owned session. A dispatched
request or sent message cannot be recalled.

## Recovery

Use a private persistent root. Serialize deliveries for the same job. A
reservation precedes inference. A completed job records its session ID, and
redelivery verifies the saved result against the event, identity and decision
revisions. A pending or damaged reservation needs operator reconciliation
before retry to avoid duplicate charges. Preserve the returned job ID,
session ID, verified receipts and delivery status in the host audit trail.

A lost acknowledgement leaves the outbox pending. Once the original worker
has stopped, check the destination. Call `ReviewChat.Outbox.reconcile/3`
with the outbox directory, saved reply and either `{:sent, timestamp}` or
`:absent`. Only confirmed absence permits another post. A production host
owns authentication, scheduling, durable job claims, retention, transport
idempotency and final authorization at send time. Separate scopes and the
external transport do not share an atomic transaction.

## Measure recall offline

The [scripted comparison](MEASUREMENTS.md) replays two frozen histories.
Run `mix run examples/agents/standing/search_report.exs --episodes` for
the four baseline policies. Add `--compare` to include the optional
scripted ranking and extraction experiments. Neither changes the standing
agent, starts a model service or needs credentials.
